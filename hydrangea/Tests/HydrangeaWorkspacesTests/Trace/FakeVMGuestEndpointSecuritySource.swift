import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces

/// A scripted guest agent for the Endpoint Security pump: a per-VM status timeline, and per-VM,
/// per-boot queues of event lines. Every drain is answered the way the guest agent answers: the
/// reply is built as wire JSON (``VMGuestEndpointSecurityWire/reply(status:bootID:eventLines:truncated:)``)
/// and then decoded, so the decoder runs on every test.
///
/// The timeline is read by every `status` and `drain` call: each call takes the front entry and
/// drops it while more remain, so the last entry sticks. A nil entry is an unreachable agent (a
/// drain throws). A drain honours `afterSeq` and `maxBytes`, and sets `truncated` when lines remain.
actor FakeVMGuestEndpointSecuritySource: VMGuestEndpointSecuritySource {
    struct Request: Sendable, Equatable {
        let vm: String
        let afterSeq: UInt64
        let maxBytes: Int
    }

    struct DrainFailed: Error {}

    /// The corpus's own neutral identifier.
    static let extensionID = "com.example.guest.es"
    static let capability = VMGuestEndpointSecurityCapability(expectedExtensionID: extensionID)

    static func status(
        _ state: VMGuestEndpointSecurityState, extensionID: String? = extensionID, version: Int = 4
    ) -> VMGuestEndpointSecurityStatus {
        VMGuestEndpointSecurityStatus(
            state: .known(state), extensionID: extensionID, extensionVersion: "1.0",
            agentWireVersion: version, reason: state == .active ? nil : "scripted")
    }

    private struct Line {
        let seq: UInt64
        let text: String
    }

    private var timelines: [String: [VMGuestEndpointSecurityStatus?]] = [:]
    private var boots: [String: String] = [:]
    private var queues: [String: [Line]] = [:]
    private var sequences: [String: UInt64] = [:]
    private var dropped: [String: UInt64] = [:]
    private var failing: Set<String> = []
    private(set) var requests: [Request] = []
    private(set) var statusCalls = 0

    init(vm: String? = nil, status: VMGuestEndpointSecurityStatus? = nil, bootID: String = "boot-a") {
        if let vm {
            timelines[vm] = [status]
            boots[vm] = bootID
        }
    }

    // MARK: Script

    func script(vm: String, statuses: [VMGuestEndpointSecurityStatus?]) {
        timelines[vm] = statuses.isEmpty ? [nil] : statuses
    }

    func setStatus(vm: String, _ status: VMGuestEndpointSecurityStatus?) {
        timelines[vm] = [status]
    }

    /// The guest booted again: its sequence restarts and later lines queue under `id`.
    func boot(vm: String, id: String) { boots[vm] = id }

    func failNextDrain(vm: String) { failing.insert(vm) }

    var drainCount: Int { requests.count }

    func requests(vm: String) -> [Request] { requests.filter { $0.vm == vm } }

    @discardableResult
    func exec(vm: String, path: String, pid: Int32 = 500, ppid: Int32 = 1) -> UInt64 {
        append(vm: vm) { seq, dropped in
            VMGuestEndpointSecurityRecord(
                seq: seq, type: .exec, pid: pid, ppid: ppid, comm: Self.basename(path), path: path,
                dropped: dropped)
        }
    }

    @discardableResult
    func write(
        vm: String, path: String, op: WorkspaceObservedWrite.Operation = .openForWrite,
        pid: Int32 = 501, comm: String = "cc"
    ) -> UInt64 {
        append(vm: vm) { seq, dropped in
            VMGuestEndpointSecurityRecord(
                seq: seq, type: .write, pid: pid, ppid: 1, comm: comm, path: path, op: op,
                dropped: dropped)
        }
    }

    @discardableResult
    func rename(vm: String, from: String, to: String) -> UInt64 {
        append(vm: vm) { seq, dropped in
            VMGuestEndpointSecurityRecord(
                seq: seq, type: .write, pid: 502, ppid: 1, comm: "mv", path: from, op: .rename,
                renameTarget: to, dropped: dropped)
        }
    }

    /// The guest lost `count` events: their sequences are skipped and `dropped` rises by `count`.
    func dropBurst(vm: String, _ count: UInt64) {
        let key = key(vm)
        sequences[key, default: 0] += count
        dropped[key, default: 0] += count
    }

    /// A line of a kind this build does not know, with the next sequence.
    @discardableResult
    func unknownKind(vm: String) -> UInt64 {
        let key = key(vm)
        let seq = sequences[key, default: 0] + 1
        sequences[key] = seq
        queues[key, default: []].append(Line(
            seq: seq, text: #"{"path":"10.0.0.1:443","seq":\#(seq),"type":"connect"}"#))
        return seq
    }

    // MARK: Source

    func status(vm: String) async -> VMGuestEndpointSecurityStatus? {
        statusCalls += 1
        return take(vm)
    }

    func drain(vm: String, afterSeq: UInt64, maxBytes: Int) async throws -> VMGuestEndpointSecurityDrain {
        requests.append(Request(vm: vm, afterSeq: afterSeq, maxBytes: maxBytes))
        if failing.remove(vm) != nil { throw DrainFailed() }
        guard let status = take(vm) else { throw DrainFailed() }
        let boot = boots[vm]
        let pending = (queues[key(vm)] ?? []).filter { $0.seq > afterSeq }
        var lines: [String] = []
        var bytes = 0
        var truncated = false
        for line in pending {
            let size = line.text.utf8.count + 1
            if !lines.isEmpty, bytes + size > maxBytes {
                truncated = true
                break
            }
            lines.append(line.text)
            bytes += size
        }
        let reply = VMGuestEndpointSecurityWire.reply(
            status: status, bootID: boot, eventLines: lines, truncated: truncated)
        // Through bytes, as the agent client would read it.
        let parsed = try JSONValue(parsing: Data(reply.canonicalString().utf8))
        return VMGuestEndpointSecurityWire.decode(reply: parsed, agentWireVersion: status.agentWireVersion)
    }

    // MARK: Internals

    private func key(_ vm: String) -> String { vm + "\u{1F}" + (boots[vm] ?? "") }

    private func take(_ vm: String) -> VMGuestEndpointSecurityStatus? {
        guard var timeline = timelines[vm], !timeline.isEmpty else { return nil }
        let front = timeline[0]
        if timeline.count > 1 {
            timeline.removeFirst()
            timelines[vm] = timeline
        }
        return front
    }

    private func append(
        vm: String, _ make: (UInt64, UInt64) -> VMGuestEndpointSecurityRecord
    ) -> UInt64 {
        let key = key(vm)
        let seq = sequences[key, default: 0] + 1
        sequences[key] = seq
        let record = make(seq, dropped[key, default: 0])
        queues[key, default: []].append(Line(seq: seq, text: record.line))
        return seq
    }

    private static func basename(_ path: String) -> String {
        path.split(separator: "/").last.map(String.init) ?? path
    }
}

import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaTrace

/// The decoder against the host's shell wire shape: each vector below is exactly what the host's
/// `wireEvent()` writes for one shell event kind (same keys, same value types), so the two sides
/// agree on one vector set.
@Suite struct HydrangeaTraceShellDecoderTests {
    static let envelope: [String: JSONValue] = [
        "sessionId": .string("S1"), "shellId": .string("sh-1"), "token": .number(7),
        "environmentKind": .string("agent"), "environmentId": .string("ctr-1"),
        "environmentLabel": .string("Container"),
    ]

    static func event(_ fields: [String: JSONValue]) -> JSONValue {
        .object(envelope.merging(fields) { _, new in new })
    }

    static let vectors: [(name: String, event: JSONValue)] = [
        ("exec", event([
            "kind": .string("exec"), "argv": .array([.string("git"), .string("status")]),
            "cwd": .string("/wt"), "exitCode": .number(0), "durationMs": .number(12),
            "pipeline": .object(["id": .number(3), "index": .number(0), "len": .number(2)]),
        ])),
        ("exec-start", event([
            "kind": .string("exec-start"), "argv": .array([.string("sleep")]),
            "cwd": .string("/wt/sub"), "elapsedMs": .number(500),
        ])),
        ("cd", event(["kind": .string("cd"), "from": .string("/wt"), "to": .string("/wt/sub")])),
        ("export", event([
            "kind": .string("export"), "op": .string("export"),
            "names": .array([.string("PATH")]),
        ])),
        ("redirect", event([
            "kind": .string("redirect"), "op": .string(">"), "fd": .number(1),
            "target": .string("out.txt"), "bytes": .number(5), "truncated": .bool(false),
            "hash": .string("fnv1a:00ff"), "previewB64": .string(Data("hello".utf8).base64EncodedString()),
        ])),
        ("cmdsub", event([
            "kind": .string("cmdsub"), "bytes": .number(3), "truncated": .bool(false),
            "hash": .string("fnv1a:0001"), "previewB64": .string(Data("abc".utf8).base64EncodedString()),
        ])),
        ("pipe", event([
            "kind": .string("pipe"), "pipelineId": .number(3), "fromIndex": .number(0),
            "toIndex": .number(1), "fromText": .string("git log"), "toText": .string("head"),
            "bytes": .number(9), "truncated": .bool(true), "hash": .string("fnv1a:0002"),
            "previewB64": .string(""),
        ])),
        ("fallback", event([
            "kind": .string("fallback"), "reason": .string("unsupported syntax"),
            "input": .string("select x in a; do :; done"),
        ])),
        ("policy", event([
            "kind": .string("policy"), "lever": .string("legacyShell"), "value": .string("1"),
            "action": .string("ignored"), "note": .string("from environment"),
        ])),
        ("dropped", event(["kind": .string("dropped"), "count": .number(4)])),
    ]

    @Test func everyWireKindDecodes() throws {
        var decoder = HydrangeaTraceShellDecoder()
        var bodies: [String: [HydrangeaTraceBody]] = [:]
        for (name, event) in Self.vectors {
            let result = decoder.decode(event)
            let decoded = try #require(result, "\(name) did not decode")
            #expect(decoded.shellID == "sh-1")
            #expect(decoded.environment == HydrangeaTraceEnvironmentRef(.container, id: "ctr-1"))
            bodies[name] = decoded.bodies
        }
        #expect(bodies["exec"] == [.shellCommand(HydrangeaTraceShellCommand(
            argv: ["git", "status"], cwd: "/wt", exitCode: 0, durationMs: 12,
            pipeline: HydrangeaTracePipelineSlot(id: 3, index: 0, length: 2), shellID: "sh-1"))])
        #expect(bodies["exec-start"] == [])
        // The redirect resolves against the cwd the `cd` set, and is also a weak write.
        guard let redirect = bodies["redirect"], redirect.count == 2,
            case .shellActivity(let activity) = redirect[0],
            case .fileWrite(let write) = redirect[1]
        else {
            Issue.record("redirect bodies: \(String(describing: bodies["redirect"]))")
            return
        }
        #expect(activity.activity == .redirect && activity.payload?.preview == "hello")
        #expect(write.path == "/wt/sub/out.txt" && write.op == .redirect && write.scope == .unknown)
        guard case .shellActivity(let sub)? = bodies["cmdsub"]?.first else {
            Issue.record("cmdsub")
            return
        }
        #expect(sub.activity == .substitution)
        guard case .shellActivity(let pipe)? = bodies["pipe"]?.first else {
            Issue.record("pipe")
            return
        }
        #expect(pipe.pipelineID == 3 && pipe.toText == "head" && pipe.payload?.preview == nil)
        #expect(pipe.payload?.truncated == true)
        #expect(bodies["dropped"] == [.gap(HydrangeaTraceGap(
            source: .known(.shell), reason: .known(.shellDropped), count: 4))])
    }

}

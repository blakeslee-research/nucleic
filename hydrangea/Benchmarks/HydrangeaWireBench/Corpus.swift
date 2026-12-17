import Foundation
import HydrangeaProtocol

// The inputs: the protocol ABI fixture corpus (one representative value per message kind, the
// checked-in `.cbor.hex` files decoded back to `ClientMsg` / `HostMsg`) and the large messages the
// fixtures are too small to stand for (a 2 MiB transfer chunk, a shard, a heads page, a transcript
// chunk), built from the same types.

enum WireMessage {
    case client(ClientMsg)
    case host(HostMsg)

    func encode(_ encoder: CBOREncoder) throws -> Data {
        switch self {
        case .client(let m): return try encoder.encode(m)
        case .host(let m): return try encoder.encode(m)
        }
    }

    static func decode(direction: String, from data: Data) throws -> WireMessage {
        direction == "client"
            ? .client(try CBORDecoder().decode(ClientMsg.self, from: data))
            : .host(try CBORDecoder().decode(HostMsg.self, from: data))
    }

    func decodeAgain(from data: Data) throws {
        switch self {
        case .client: blackHole(try CBORDecoder().decode(ClientMsg.self, from: data))
        case .host: blackHole(try CBORDecoder().decode(HostMsg.self, from: data))
        }
    }
}

struct FixtureEntry {
    let direction: String  // "client" or "host"
    let tag: String
    let cbor: Data
    let message: WireMessage
}

enum Corpus {
    static func wireDialect(_ choice: DialectChoice) -> HydrangeaWireDialect {
        choice == .v1 ? .v1 : .v2
    }

    /// `fixtures/protocol-abi` of the package: from `--fixtures`, `HYDRANGEA_FIXTURES`, the source
    /// path this file was compiled from (`hydrangea/Benchmarks/HydrangeaWireBench/Corpus.swift`),
    /// or `./fixtures/protocol-abi`.
    static func fixturesRoot(_ options: Options) -> URL? {
        var candidates: [URL] = []
        if let d = options.fixturesDir { candidates.append(URL(fileURLWithPath: d)) }
        if let d = ProcessInfo.processInfo.environment["HYDRANGEA_FIXTURES"] {
            candidates.append(URL(fileURLWithPath: d))
        }
        candidates.append(
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent("fixtures/protocol-abi"))
        candidates.append(URL(fileURLWithPath: "fixtures/protocol-abi"))
        candidates.append(URL(fileURLWithPath: "hydrangea/fixtures/protocol-abi"))
        return candidates.first {
            FileManager.default.fileExists(atPath: $0.appendingPathComponent("v1/client").path)
        }
    }

    static func hexData(_ text: String) -> Data? {
        let chars = Array(text.utf8).filter { $0 != 10 && $0 != 13 && $0 != 32 }
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        func nibble(_ c: UInt8) -> UInt8? {
            switch c {
            case 48...57: return c - 48
            case 97...102: return c - 87
            case 65...70: return c - 55
            default: return nil
            }
        }
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    /// Every fixture of one dialect, both directions, decoded and checked: re-encoding the decoded
    /// value must give the checked-in bytes (otherwise the corpus and the code have drifted and a
    /// timing of "the corpus" would not be a timing of the wire).
    static func load(root: URL, dialect: DialectChoice) throws -> [FixtureEntry] {
        var entries: [FixtureEntry] = []
        let encoder = CBOREncoder(wireDialect: wireDialect(dialect))
        for direction in ["client", "host"] {
            let dir = root.appendingPathComponent("v\(dialect.rawValue)/\(direction)")
            let names = try FileManager.default.contentsOfDirectory(atPath: dir.path)
                .filter { $0.hasSuffix(".cbor.hex") }.sorted()
            for name in names {
                let text = try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
                guard let cbor = hexData(text) else { throw CorpusError.badHex(name) }
                let tag = String(name.dropLast(".cbor.hex".count))
                let message = try WireMessage.decode(direction: direction, from: cbor)
                guard try message.encode(encoder) == cbor else { throw CorpusError.drift(direction, tag) }
                entries.append(FixtureEntry(direction: direction, tag: tag, cbor: cbor, message: message))
            }
        }
        return entries
    }

    enum CorpusError: Error, CustomStringConvertible {
        case badHex(String)
        case drift(String, String)
        case missing(String)
        var description: String {
            switch self {
            case .badHex(let n): return "fixture \(n) is not hex"
            case .drift(let d, let t): return "fixture \(d)/\(t) no longer round-trips to its checked-in bytes"
            case .missing(let what): return "missing input: \(what)"
            }
        }
    }

    // MARK: Synthetic large messages

    /// Incompressible-looking bytes (xorshift), the same on every run.
    static func noise(_ count: Int) -> Data {
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        var out = Data(count: count)
        out.withUnsafeMutableBytes { raw in
            let words = raw.bindMemory(to: UInt64.self)
            for i in 0..<words.count {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                words[i] = state
            }
            var tail = words.count * 8
            while tail < count {
                state ^= state << 13; state ^= state >> 7; state ^= state << 17
                raw[tail] = UInt8(truncatingIfNeeded: state >> 24)
                tail += 1
            }
        }
        return out
    }

    static func hex64(_ i: Int) -> String {
        var s = String(i, radix: 16)
        s = String(repeating: "0", count: max(0, 16 - s.count)) + s
        return String(repeating: s, count: 4)
    }

    static func transferChunk(bytes: Int) -> ClientMsg {
        .transferChunk(TransferChunk(
            transferID: "transfer-bench", kind: .backendPayload, chunkIndex: 0, chunkCount: 1,
            sha256: hex64(1), data: noise(bytes), itemID: "native"))
    }

    static func shardData(bytes: Int) -> HostMsg {
        .hydrangeaShardData(HydrangeaBlobData(
            requestID: "bench-request", projectUUID: UUID(), id: hex64(2), blob: noise(bytes)))
    }

    /// A heads page: `count` heads, each with a 64-hex manifest id and a few retained roots, about
    /// 230 bytes encoded apiece.
    static func headsReply(count: Int) -> HostMsg {
        let project = UUID()
        let heads = (0..<count).map { i in
            HydrangeaHead(
                key: HydrangeaStreamKey(projectUUID: project, stream: .history, sessionID: "session-\(i)"),
                manifestID: hex64(i), ownerGeneration: 3, snapshotSeq: UInt64(i + 1),
                ownerDeviceID: "device-\(i % 7)", keyGeneration: 1)
        }
        return .hydrangeaHeads(HydrangeaHeadsReply(requestID: "bench-heads", heads: heads))
    }

    /// A transcript chunk of `count` events (the protocol's per-batch maximum is 500): assistant
    /// prose, tool calls with JSON input, tool results with nested JSON content, file changes.
    static func transcriptChunk(count: Int, template: AgentEvent?) -> HostMsg {
        let session = template?.sessionID ?? SessionID(rawValue: "bench-session")
        let backend = template?.backend ?? .claudeCode
        let at = template?.at ?? Date(timeIntervalSince1970: 1_700_000_000)
        let prose = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 14)
        var events: [AgentEvent] = []
        events.reserveCapacity(count)
        for i in 0..<count {
            let kind: AgentEvent.Kind
            switch i % 5 {
            case 0, 1:
                kind = .assistantText(TextChunk(messageID: "m-\(i / 5)", text: prose, isPartial: false))
            case 2:
                kind = .toolCallCompleted(ToolCall(
                    toolCallID: "call-\(i)", name: "Bash",
                    input: .object([
                        "command": .string("git diff --stat HEAD~\(i)"),
                        "timeout": .number(120_000), "description": .string("Show the change summary"),
                    ])))
            case 3:
                kind = .toolResult(ToolResult(
                    toolCallID: "call-\(i - 1)",
                    content: .array((0..<8).map { j in
                        .object([
                            "type": .string("text"), "text": .string("line \(j) of the output of step \(i)"),
                            "ok": .bool(j % 2 == 0), "n": .number(Double(j) * 1.5),
                        ])
                    }),
                    isError: false))
            default:
                kind = .fileChange(FileChange(
                    path: "Sources/Module\(i % 9)/File\(i).swift", kind: .update, toolCallID: "call-\(i - 2)"))
            }
            events.append(AgentEvent(
                sessionID: session, seq: UInt64(i + 1), at: at, backend: backend,
                nativeType: "bench", kind: kind))
        }
        return .transcriptChunk(TranscriptChunk(
            requestID: "bench-transcript", sessionID: session, batchIndex: 0, events: events))
    }

    /// A JSON value tree like a tool result: `breadth` objects of a dozen mixed fields.
    static func jsonTree(breadth: Int) -> JSONValue {
        .array((0..<breadth).map { i in
            .object([
                "id": .number(Double(i)), "name": .string("item-\(i)"), "ok": .bool(i % 3 == 0),
                "ratio": .number(Double(i) / 7), "tags": .array([.string("a"), .string("b"), .null]),
                "nested": .object(["x": .number(1), "y": .string("why"), "z": .array([.number(2), .number(3)])]),
            ])
        })
    }
}

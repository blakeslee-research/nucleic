import Foundation
import NucleicProtocol

struct OpenAIResponseEvent: Sendable, Equatable {
    let type: String
    let value: JSONValue

    init?(data: String, explicitEvent: String?) {
        guard data != "[DONE]", let value = try? JSONValue(parsing: data) else { return nil }
        let type = explicitEvent ?? value["type"]?.stringValue
        guard let type else { return nil }
        self.type = type
        self.value = value
    }
}

struct SSEFrame: Sendable, Equatable {
    let raw: Data
    let event: String?
    let data: String
    let isComment: Bool
}

/// Byte-oriented so a feed boundary in the middle of a UTF-8 scalar cannot corrupt an event.
struct IncrementalSSEParser: Sendable {
    private var buffer = Data()

    mutating func feed(_ bytes: Data) -> [SSEFrame] {
        buffer.append(bytes)
        var result: [SSEFrame] = []
        while let boundary = nextBoundary() {
            let payload = Data(buffer[..<boundary.lowerBound])
            let rawEnd = boundary.upperBound
            let raw = Data(buffer[..<rawEnd])
            buffer.removeSubrange(..<rawEnd)
            if let frame = Self.parse(payload: payload, raw: raw) { result.append(frame) }
        }
        return result
    }

    mutating func finish() -> [SSEFrame] {
        guard !buffer.isEmpty else { return [] }
        let payload = buffer
        buffer.removeAll(keepingCapacity: false)
        return Self.parse(payload: payload, raw: payload).map { [$0] } ?? []
    }

    private func nextBoundary() -> Range<Data.Index>? {
        let lf = buffer.range(of: Data([0x0a, 0x0a]))
        let crlf = buffer.range(of: Data([0x0d, 0x0a, 0x0d, 0x0a]))
        switch (lf, crlf) {
        case (.none, .none): return nil
        case (.some(let range), .none), (.none, .some(let range)): return range
        case (.some(let lhs), .some(let rhs)):
            return lhs.lowerBound < rhs.lowerBound ? lhs : rhs
        }
    }

    private static func parse(payload: Data, raw: Data) -> SSEFrame? {
        let text = String(decoding: payload, as: UTF8.self)
        if text.isEmpty { return nil }
        var event: String?
        var dataLines: [String] = []
        var commentOnly = true
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.last == "\r" ? rawLine.dropLast() : rawLine[...]
            if line.hasPrefix(":") { continue }
            commentOnly = false
            if line.hasPrefix("event:") {
                event = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("data:") {
                var value = line.dropFirst(5)
                if value.first == " " { value = value.dropFirst() }
                dataLines.append(String(value))
            }
        }
        return SSEFrame(raw: raw, event: event, data: dataLines.joined(separator: "\n"), isComment: commentOnly)
    }
}

enum OpenAIResponsesCapabilities {
    static func supportsSampling(model: String) -> Bool {
        !model.lowercased().hasPrefix("gpt-5") && !model.lowercased().contains("codex")
    }

    static func supportsStop(model: String) -> Bool {
        !model.lowercased().hasPrefix("gpt-5") && !model.lowercased().contains("codex")
    }
}

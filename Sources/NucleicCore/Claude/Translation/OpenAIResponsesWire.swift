import Foundation
import HydrangeaProtocol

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
    /// OpenAI's reasoning models reject `temperature`/`top_p` and `stop`, so the translator has to
    /// drop both rather than forward Claude's values. Keyed on the model string because that is all
    /// the proxy has: every GPT-5-and-later SKU and anything Codex-branded is a reasoning model.
    /// A SKU missed here fails loudly upstream (a 400 on the first turn), so the test must err
    /// toward treating a new `gpt-N` as reasoning.
    private static func isReasoningModel(_ model: String) -> Bool {
        let model = model.lowercased()
        return model.hasPrefix("gpt-5") || model.hasPrefix("gpt-6") || model.contains("codex")
    }

    static func supportsSampling(model: String) -> Bool { !isReasoningModel(model) }

    static func supportsStop(model: String) -> Bool { !isReasoningModel(model) }
}

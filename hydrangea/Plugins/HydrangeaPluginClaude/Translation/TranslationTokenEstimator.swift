import Foundation
import HydrangeaProtocol

public enum TranslationTokenEstimator {
    /// Returns the minimal Anthropic count_tokens response. The estimate deliberately rounds high:
    /// UTF-8 text/schema bytes use three bytes per token, each image reserves 2,048 tokens, and a
    /// final 10% safety margin makes compaction happen before a foreign provider's hard limit.
    public static func response(for requestData: Data) throws -> Data {
        let request = try AnthropicMessagesRequest(data: requestData)
        return try JSONValue.object([
            "input_tokens": .number(Double(inputTokens(for: request))),
        ]).encodedData()
    }

    static func inputTokens(for request: AnthropicMessagesRequest) -> Int {
        var estimate = 16
        if let system = request.system { estimate += tokenEstimate(system) + 8 }
        for message in request.messages {
            estimate += 12
            for block in message.content {
                if block.type == "image" {
                    estimate += 2_048
                } else {
                    estimate += tokenEstimate(.object(block.object)) + 6
                }
            }
        }
        for tool in request.tools {
            estimate += tokenEstimate(.object(tool.object)) + 48
        }
        return max(1, Int(ceil(Double(estimate) * 1.10)))
    }

    private static func tokenEstimate(_ value: JSONValue) -> Int {
        switch value {
        case .null, .bool, .number:
            return 1
        case .string(let value):
            return max(1, (value.utf8.count + 2) / 3)
        case .array(let values):
            return 2 + values.reduce(0) { $0 + tokenEstimate($1) + 1 }
        case .object(let object):
            if object["type"]?.stringValue == "image" {
                return 2_048
            }
            // Do not charge raw base64 bytes as text; image content gets a provider-independent
            // conservative visual allowance wherever it appears, including inside tool results.
            return 2 + object.reduce(0) { partial, item in
                let valueTokens = item.key == "data" && object["type"]?.stringValue == "base64"
                    ? 0 : tokenEstimate(item.value)
                return partial + max(1, (item.key.utf8.count + 2) / 3) + valueTokens + 1
            }
        }
    }
}

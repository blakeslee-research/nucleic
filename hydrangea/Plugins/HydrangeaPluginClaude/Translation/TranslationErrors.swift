import Foundation
import HydrangeaProtocol

public enum TranslationEngineError: Error, Sendable, Equatable, CustomStringConvertible {
    case invalidRequest(String)
    case unsupportedFeature(String)
    case invalidUpstreamEvent(String)

    public var description: String {
        switch self {
        case .invalidRequest(let message), .unsupportedFeature(let message),
            .invalidUpstreamEvent(let message):
            return message
        }
    }
}

public struct TranslationErrorResponse: Sendable {
    public let status: Int
    public let headers: [(name: String, value: String)]
    public let body: Data

    public init(status: Int, headers: [(name: String, value: String)], body: Data) {
        self.status = status
        self.headers = headers
        self.body = body
    }
}

public enum TranslationErrors {
    /// Normalizes an OpenAI/xAI error without hiding its useful provider wording. Already-Anthropic
    /// envelopes are passed through, and Retry-After is copied case-insensitively.
    public static func response(
        status: Int,
        upstreamBody: Data? = nil,
        upstreamHeaders: [(name: String, value: String)] = [],
        requestID: String = "req_\(UUID().uuidString.lowercased())"
    ) -> TranslationErrorResponse {
        let parsed = upstreamBody.flatMap { try? JSONValue(parsing: $0) }
        let root = parsed?.objectValue
        let alreadyAnthropic = root?["type"]?.stringValue == "error"
            && root?["error"]?["type"]?.stringValue != nil
        let body: Data
        if alreadyAnthropic, let upstreamBody {
            body = upstreamBody
        } else {
            let upstreamType = root?["error"]?["type"]?.stringValue
                ?? root?["type"]?.stringValue
            let message = root?["error"]?["message"]?.stringValue
                ?? root?["message"]?.stringValue
                ?? root?["detail"]?.stringValue
                ?? String(data: upstreamBody ?? Data(), encoding: .utf8)
                ?? "Upstream request failed"
            body = envelope(
                status: status,
                message: message.isEmpty ? "Upstream request failed" : message,
                upstreamType: upstreamType,
                requestID: root?["request_id"]?.stringValue ?? requestID)
                .encodedDataOrEmpty
        }

        var headers = [(name: "content-type", value: "application/json")]
        if let retryAfter = upstreamHeaders.first(where: {
            $0.name.caseInsensitiveCompare("retry-after") == .orderedSame
        }) {
            headers.append((name: "retry-after", value: retryAfter.value))
        }
        return TranslationErrorResponse(status: status, headers: headers, body: body)
    }

    public static func envelope(
        status: Int,
        message: String,
        upstreamType: String? = nil,
        requestID: String = "req_\(UUID().uuidString.lowercased())"
    ) -> JSONValue {
        [
            "type": "error",
            "error": [
                "type": .string(errorType(status: status, upstreamType: upstreamType)),
                "message": .string(message),
            ],
            "request_id": .string(requestID),
        ]
    }

    public static func sseEvent(
        status: Int,
        message: String,
        upstreamType: String? = nil,
        requestID: String = "req_\(UUID().uuidString.lowercased())"
    ) -> Data {
        AnthropicSSE.frame(
            event: "error",
            value: envelope(
                status: status, message: message, upstreamType: upstreamType,
                requestID: requestID))
    }

    public static func errorType(status: Int, upstreamType: String? = nil) -> String {
        let type = upstreamType?.lowercased() ?? ""
        if type.contains("rate") || type.contains("quota") { return "rate_limit_error" }
        if type.contains("overload") { return "overloaded_error" }
        if type.contains("auth") || type.contains("invalid_api_key") { return "authentication_error" }
        if type.contains("permission") || type.contains("forbidden") { return "permission_error" }
        if type.contains("context") { return "invalid_request_error" }
        switch status {
        case 400: return "invalid_request_error"
        case 401: return "authentication_error"
        case 403: return "permission_error"
        case 404: return "not_found_error"
        case 413: return "request_too_large"
        case 429: return "rate_limit_error"
        case 529: return "overloaded_error"
        case 500...599: return "api_error"
        default: return "api_error"
        }
    }

    public static func status(forAnthropicErrorType type: String?) -> Int {
        switch type?.lowercased() {
        case "invalid_request_error": return 400
        case "authentication_error": return 401
        case "permission_error": return 403
        case "not_found_error": return 404
        case "request_too_large": return 413
        case "rate_limit_error": return 429
        case "overloaded_error": return 529
        default: return 502
        }
    }
}

private extension JSONValue {
    var encodedDataOrEmpty: Data { (try? encodedData()) ?? Data() }
}

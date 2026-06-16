import Foundation

/// Decoding + answer-encoding for Claude Code's built-in `AskUserQuestion` tool.
///
/// `AskUserQuestion` is not a permission gate — the CLI calls it to *collect* the
/// user's choices and expects the answers back inside the permission reply's
/// `updatedInput`. If we reply `allow` with the input unchanged, the CLI records
/// no selection and reports "the user did not answer the questions". So we parse
/// the questions, surface a picker (see `AskUserQuestionBar`), and fold the
/// selections into `updatedInput` here via ``updatedInput(original:selections:)``.
///
/// Wire format (Agent SDK "Handle approvals and user input"): `updatedInput`
/// carries the original `questions` array unchanged plus an `answers` object whose
/// keys are the exact question text and whose values are the chosen option
/// `label`(s) — a string for single-select, an array for `multiSelect`.
public enum AskUserQuestion {
    public static let toolName = "AskUserQuestion"

    public struct Option: Sendable, Equatable, Identifiable {
        public let label: String
        public let description: String?
        public var id: String { label }
    }

    public struct Question: Sendable, Equatable, Identifiable {
        public let header: String?
        public let question: String
        public let multiSelect: Bool
        public let options: [Option]
        public var id: String { question }
    }

    /// Parse the tool input into questions, or `nil` if the payload doesn't carry
    /// a `questions` array (i.e. it isn't an AskUserQuestion call we understand).
    public static func questions(from input: JSONValue) -> [Question]? {
        guard let raw = input["questions"]?.arrayValue, !raw.isEmpty else { return nil }
        return raw.map { q in
            Question(
                header: q["header"]?.stringValue,
                question: q["question"]?.stringValue ?? "",
                multiSelect: q["multiSelect"]?.boolValue ?? false,
                options: (q["options"]?.arrayValue ?? []).map { o in
                    Option(
                        label: o["label"]?.stringValue ?? "",
                        description: o["description"]?.stringValue)
                })
        }
    }

    /// Build the `updatedInput` payload that carries the user's selections back to
    /// the CLI. `selections` maps each question's text to the chosen label(s);
    /// free-text answers are passed through verbatim as their own label.
    public static func updatedInput(original: JSONValue, selections: [String: [String]])
        -> JSONValue
    {
        var answers: [String: JSONValue] = [:]
        for question in questions(from: original) ?? [] {
            let picked = selections[question.question] ?? []
            answers[question.question] =
                question.multiSelect
                ? .array(picked.map(JSONValue.string))
                : .string(picked.first ?? "")
        }
        var object = original.objectValue ?? [:]
        object["answers"] = .object(answers)
        return .object(object)
    }

    /// Recover the user's recorded choices from the tool *result* the CLI emits once the
    /// questions are answered. The streamed/persisted `tool_use` input carries only the
    /// questions — the selections we fold into `updatedInput` never reappear there — so the
    /// answer for each question lives in the result text, which has the shape:
    ///
    ///     Your questions have been answered: "<question>"="<answer>", "<q2>"="<a2>". You can now continue…
    ///
    /// For each known question we read the answer between the `="…"` quotes that follow its
    /// exact text (matching the literal text, so punctuation inside a question doesn't trip a
    /// pattern). Questions with no match — or an empty answer — are omitted, so an empty map
    /// means "no answers found" (still pending, or an unexpected result shape).
    public static func answers(in resultText: String, for questions: [Question]) -> [String: String] {
        var out: [String: String] = [:]
        for question in questions {
            if let answer = answer(in: resultText, question: question.question), !answer.isEmpty {
                out[question.question] = answer
            }
        }
        return out
    }

    /// The answer recorded for `question` in `resultText`, or nil when absent: locate
    /// `"<question>"="` and read up to the next `"`.
    private static func answer(in resultText: String, question: String) -> String? {
        guard let opened = resultText.range(of: "\"\(question)\"=\"") else { return nil }
        let rest = resultText[opened.upperBound...]
        guard let close = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<close])
    }
}

import Foundation
import Testing

@testable import NucleicCore

/// `AskUserQuestion` parsing + answer encoding: replying `allow` with the input
/// unchanged makes the CLI report "the user did not answer the questions", so the
/// selections must land in `updatedInput.answers` keyed by the exact question text
/// (string for single-select, array for multiSelect).
@Suite struct AskUserQuestionTests {
    let input: JSONValue = [
        "questions": [
            [
                "header": "Format",
                "question": "How should I format the output?",
                "multiSelect": false,
                "options": [
                    ["label": "Summary", "description": "Brief overview"],
                    ["label": "Detailed", "description": "Full explanation"],
                ],
            ],
            [
                "header": "Sections",
                "question": "Which sections should I include?",
                "multiSelect": true,
                "options": [
                    ["label": "Intro", "description": "Opening"],
                    ["label": "Conclusion", "description": "Closing"],
                ],
            ],
        ]
    ]

    @Test func parsesQuestionsOptionsAndMultiSelect() {
        let questions = AskUserQuestion.questions(from: input)
        #expect(questions?.count == 2)
        #expect(questions?[0].header == "Format")
        #expect(questions?[0].multiSelect == false)
        #expect(questions?[0].options.map(\.label) == ["Summary", "Detailed"])
        #expect(questions?[1].multiSelect == true)
    }

    @Test func nonQuestionInputReturnsNil() {
        #expect(AskUserQuestion.questions(from: ["command": "ls"]) == nil)
        #expect(AskUserQuestion.questions(from: ["questions": []]) == nil)
    }

    @Test func singleSelectAnswerIsAStringMultiSelectIsAnArray() {
        let updated = AskUserQuestion.updatedInput(
            original: input,
            selections: [
                "How should I format the output?": ["Summary"],
                "Which sections should I include?": ["Intro", "Conclusion"],
            ])

        let answers = updated["answers"]
        #expect(answers?["How should I format the output?"] == .string("Summary"))
        #expect(
            answers?["Which sections should I include?"]
                == .array([.string("Intro"), .string("Conclusion")]))
        // Original questions are preserved alongside the answers.
        #expect(updated["questions"]?.arrayValue?.count == 2)
    }

    @Test func unselectedSingleSelectGetsEmptyString() {
        let updated = AskUserQuestion.updatedInput(original: input, selections: [:])
        #expect(updated["answers"]?["How should I format the output?"] == .string(""))
        #expect(updated["answers"]?["Which sections should I include?"] == .array([]))
    }

    /// The selections we fold into `updatedInput` never reappear in the persisted `tool_use`
    /// input — they come back only in the result text the CLI emits. Recover them from there
    /// so a scrolled-back transcript can render what the user picked. The format is a flat
    /// `"<question>"="<answer>"` list; matching the exact question text tolerates the em-dashes
    /// and quotes the CLI echoes verbatim.
    @Test func parsesAnswersFromResultText() {
        let questions = AskUserQuestion.questions(from: input) ?? []
        let result =
            "Your questions have been answered: "
            + "\"How should I format the output?\"=\"Detailed\", "
            + "\"Which sections should I include?\"=\"Intro, Conclusion\". "
            + "You can now continue with these answers in mind."

        let answers = AskUserQuestion.answers(in: result, for: questions)
        #expect(answers["How should I format the output?"] == "Detailed")
        #expect(answers["Which sections should I include?"] == "Intro, Conclusion")
    }

    @Test func unmatchedOrPendingQuestionsAreOmitted() {
        let questions = AskUserQuestion.questions(from: input) ?? []
        // A result that only answered the first question, plus a pre-answer placeholder.
        let partial =
            "Your questions have been answered: \"How should I format the output?\"=\"Summary\"."
        let answers = AskUserQuestion.answers(in: partial, for: questions)
        #expect(answers["How should I format the output?"] == "Summary")
        #expect(answers["Which sections should I include?"] == nil)

        #expect(AskUserQuestion.answers(in: "", for: questions).isEmpty)
    }
}

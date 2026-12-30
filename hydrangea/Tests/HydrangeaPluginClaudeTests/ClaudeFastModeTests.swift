import Foundation
import HydrangeaProtocol
import Testing

@testable import HydrangeaPluginClaude

/// Fast mode's launch contract and what the transcript says when a turn does not get it. The line
/// shapes are captured from `claude` 2.1.358 run against a mock API that refuses fast requests.
@Suite struct ClaudeFastModeTests {
    // MARK: Launch settings

    @Test func standardSpeedLeavesTheConfiguredSettingsAlone() {
        #expect(ClaudeCommandLine.settings(base: nil, fastMode: false) == nil)
        #expect(ClaudeCommandLine.settings(base: "/etc/s.json", fastMode: false) == "/etc/s.json")
    }

    @Test func fastModeIsMergedIntoInlineAndFileSettings() throws {
        #expect(ClaudeCommandLine.settings(base: nil, fastMode: true) == #"{"fastMode":true}"#)

        let inline = try #require(
            ClaudeCommandLine.settings(base: #"{"theme":"dark","fastMode":false}"#, fastMode: true))
        let merged = try JSONValue(parsing: inline)
        #expect(merged["theme"]?.stringValue == "dark")
        #expect(merged["fastMode"]?.boolValue == true)

        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("fast-\(UUID().uuidString).json")
        try Data(#"{"theme":"light"}"#.utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let fromFile = try JSONValue(
            parsing: #require(ClaudeCommandLine.settings(base: file.path, fastMode: true)))
        #expect(fromFile["theme"]?.stringValue == "light")
        #expect(fromFile["fastMode"]?.boolValue == true)
    }

    /// The step hook and fast mode share the CLI's one `--settings`.
    @Test func theStepHookKeepsFastMode() {
        let hook = ClaudeStepBoundary.hookSettings(baseURL: "http://127.0.0.1:1", token: "t")
        let merged = ClaudeStepBoundary.mergedSettings(
            base: ClaudeCommandLine.settings(base: nil, fastMode: true), hookSettings: hook)
        #expect(merged["fastMode"]?.boolValue == true)
        #expect(merged["hooks"]?["PreToolUse"]?.arrayValue?.count == 1)
    }

    // MARK: Transcript notes

    private func notes(_ decoder: ClaudeStreamDecoder, _ line: String) -> [String] {
        decoder.decode(line: Data(line.utf8)).compactMap {
            if case .note(let note) = $0.kind { note.text } else { nil }
        }
    }

    private func result(_ state: String) -> String {
        #"{"type":"result","subtype":"success","is_error":false,"result":"hi","fast_mode_state":"\#(state)"}"#
    }

    @Test func aTurnServedFastSaysNothing() {
        #expect(notes(ClaudeStreamDecoder(fastModeRequested: true), result("on")).isEmpty)
    }

    @Test func aFallbackIsReportedOnceUntilTheStateChanges() {
        let decoder = ClaudeStreamDecoder(fastModeRequested: true)
        #expect(notes(decoder, result("cooldown")) == [ClaudeStreamDecoder.fastModeCooldownText])
        #expect(notes(decoder, result("cooldown")).isEmpty)
        #expect(notes(decoder, result("on")).isEmpty)
        #expect(notes(decoder, result("cooldown")) == [ClaudeStreamDecoder.fastModeCooldownText])
        #expect(notes(decoder, result("off")) == [ClaudeStreamDecoder.fastModeRefusedText])
    }

    /// Every ordinary run reports `off`; only a run that asked for fast mode has anything to say.
    @Test func aStandardRunIsNeverToldAboutFastMode() {
        #expect(notes(ClaudeStreamDecoder(), result("off")).isEmpty)
        #expect(notes(ClaudeStreamDecoder(), result("cooldown")).isEmpty)
    }

    @Test func theNoteComesBeforeTheTurnEnds() {
        let kinds = ClaudeStreamDecoder(fastModeRequested: true)
            .decode(line: Data(result("off").utf8)).map(\.kind)
        guard case .note = kinds.first, case .turnCompleted = kinds.last else {
            Issue.record("expected a note then turnCompleted, got \(kinds)")
            return
        }
    }

    /// Out of credits, the CLI keeps reporting `on`, so the notification is the only signal.
    @Test func runningOutOfCreditsIsReportedFromTheNotification() {
        let line =
            #"{"type":"system","subtype":"notification","key":"fast-mode-overage-rejected","text":"Fast mode disabled · Out of usage credits","priority":"immediate"}"#
        #expect(
            notes(ClaudeStreamDecoder(fastModeRequested: true), line)
                == [ClaudeStreamDecoder.fastModeOutOfCreditsText])
        // Any other notification stays raw.
        #expect(
            notes(
                ClaudeStreamDecoder(fastModeRequested: true),
                #"{"type":"system","subtype":"notification","key":"other","text":"x"}"#).isEmpty)
    }
}

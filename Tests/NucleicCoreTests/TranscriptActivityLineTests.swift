import Foundation
import Testing

@testable import NucleicCore

/// Activity lines (`NoteActivity`): a present-progressive transcript line ("Suspending the macOS
/// VM…") must switch to past tense once its activity is over — rewritten in place by its finished
/// note, or settled to its declared past form by the next turn boundary when no finished note ever
/// arrives — and the incremental projector must agree with the one-shot fold on every prefix.
@Suite struct TranscriptActivityLineTests {
    typealias Stream = IncrementalTranscriptProjectionTests.Stream

    /// Visible note texts at the top level, in order.
    static func noteTexts(_ items: [TranscriptItem]) -> [String] {
        items.compactMap {
            guard case .event(let event) = $0, case .note(let note) = event.kind else { return nil }
            return note.text
        }
    }

    static func notes(_ items: [TranscriptItem]) -> [NoteEvent] {
        items.compactMap {
            guard case .event(let event) = $0, case .note(let note) = event.kind else { return nil }
            return note
        }
    }

    // MARK: - Settling

    @Test func liveLineStaysPresentTenseUntilItEnds() {
        let s = Stream()
        s.started()
        s.user("u0", "suspend it")
        s.activityStarted("a1", "Suspending the macOS VM…", settled: "Suspended the macOS VM.")
        #expect(Self.noteTexts(TranscriptProjection.items(s.events)) == ["Suspending the macOS VM…"])
    }

    @Test func finishedNoteRewritesTheStartedLineInPlace() {
        let s = Stream()
        s.started()
        s.user("u0", "suspend it")
        s.activityStarted("a1", "Suspending the macOS VM…", settled: "Suspended the macOS VM.")
        s.textFinal("m0", "Working on it.")
        s.activityFinished("a1", "Couldn't suspend the macOS VM.")
        let items = TranscriptProjection.items(s.events)
        // One row, at the started line's position, carrying the real outcome.
        #expect(Self.noteTexts(items) == ["Couldn't suspend the macOS VM."])
        let noteIndex = items.firstIndex { if case .event(let e) = $0, case .note = e.kind { return true }; return false }
        let textIndex = items.firstIndex { if case .assistant = $0 { return true }; return false }
        #expect(noteIndex != nil && textIndex != nil && noteIndex! < textIndex!)
    }

    @Test(arguments: ["turnCompleted", "runFinished", "userText"])
    func turnBoundarySettlesAnUnfinishedLine(boundary: String) {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        s.activityStarted("a1", "Booting the Linux VM…", settled: "Booted the Linux VM.")
        switch boundary {
        case "turnCompleted": s.turn()
        case "runFinished": s.finished()
        default: s.user("u1", "next")
        }
        #expect(Self.noteTexts(TranscriptProjection.items(s.events)) == ["Booted the Linux VM."])
    }

    @Test func finishedWithoutItsStartedLineRendersStandalone() {
        let s = Stream()
        s.started()
        s.activityFinished("gone", "Stopped the Linux container box.")
        #expect(Self.noteTexts(TranscriptProjection.items(s.events)) == ["Stopped the Linux container box."])
    }

    /// The settled row keeps `narratesTool`, so the lifecycle tool's redundant card still drops.
    @Test func narratedLifecycleCardStillDropsOnceSettled() {
        let s = Stream()
        s.started()
        s.user("u0", "shut it down")
        s.toolStart("vm1", MCPApprovalServer.qualifiedMacVMControlToolName, .object(["op": .string("stop")]))
        s.toolComplete("vm1", MCPApprovalServer.qualifiedMacVMControlToolName, .object(["op": .string("stop")]))
        s.activityStarted(
            "a1", "Shutting down the macOS VM…", settled: "Shut down the macOS VM.", narratesTool: true)
        s.activityFinished("a1", "Shut down the macOS VM.")
        s.result("vm1")
        let items = TranscriptProjection.items(s.events)
        #expect(Self.noteTexts(items) == ["Shut down the macOS VM."])
        #expect(!items.contains { if case .tool = $0 { return true }; return false })
    }

    /// A VM-opened outcome brings its "Open VM Monitor" button onto the settled row.
    @Test func outcomeCarriesItsVMMonitorButton() {
        let s = Stream()
        s.started()
        s.user("u0", "resume")
        s.activityStarted("a1", "Resuming the macOS VM…", settled: "Resumed the macOS VM.")
        s.activityFinished(
            "a1", "Resumed the macOS VM. Open the VM Monitor to watch its screen.", vmMonitor: true)
        let note = Self.notes(TranscriptProjection.items(s.events)).first
        #expect(note?.vmMonitor == true)
        #expect(note?.text == "Resumed the macOS VM. Open the VM Monitor to watch its screen.")
    }

    /// The row keeps its seq id while its text changes, so view diffing must still see the change.
    @Test func viewIdentityTracksTheSettledText() {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        s.activityStarted("a1", "Running in the macOS VM: make", settled: "Ran in the macOS VM: make")
        let live = TranscriptProjection.items(s.events)
        s.activityFinished("a1", "Ran in the macOS VM: make")
        let settled = TranscriptProjection.items(s.events)
        let liveRow = live.last!, settledRow = settled.last!
        #expect(liveRow.id == settledRow.id)
        #expect(!liveRow.hasSameViewIdentityAndText(as: settledRow))
    }

    // MARK: - Incremental equivalence

    @Test func incrementalProjectionMatchesAcrossActivities() {
        let s = Stream()
        s.started()
        for i in 0..<6 {
            s.user("u\(i)", "turn \(i)")
            s.textFinal("pre\(i)", "on it")
            s.toolStart("t\(i)", MCPApprovalServer.qualifiedMacVMControlToolName)
            s.toolComplete("t\(i)", MCPApprovalServer.qualifiedMacVMControlToolName)
            s.activityStarted(
                "life\(i)", "Suspending the macOS VM…", settled: "Suspended the macOS VM.",
                narratesTool: true)
            s.textFinal("mid\(i)", "waiting")
            if i % 3 != 2 { s.activityFinished("life\(i)", "Suspended the macOS VM.") }
            s.result("t\(i)")
            // An activity left open across the tool's result and later prose, settled only by
            // the boundary on every third turn.
            s.activityStarted("run\(i)", "Running in the Linux VM: ls", settled: "Ran in the Linux VM: ls")
            for j in 0..<3 {
                s.toolStart("b\(i)-\(j)", "Bash", .object(["command": .string("echo \(j)")]))
                s.toolComplete("b\(i)-\(j)", "Bash", .object(["command": .string("echo \(j)")]))
                s.result("b\(i)-\(j)")
                s.textFinal("m\(i)-\(j)", "step \(j)")
            }
            if i % 3 == 0 { s.activityFinished("run\(i)", "Ran (exit 1) in the Linux VM: ls") }
            if i % 2 == 0 { s.turn() } else { s.finished() }
        }
        // An activity that opens after the run ended (autoship) and closes on the next message.
        s.activityStarted("ship", "Autoship: merging into dev…", settled: "Autoship: merge into dev ended.")
        s.user("late", "anything else?")
        s.textFinal("bye", "no")
        s.turn()
        IncrementalTranscriptProjectionTests().assertEquivalent(s.events)
    }

    /// A finished note arriving after its started line was already sealed (and settled by its
    /// boundary) must still land — through the projector's sealed-id reset.
    @Test func lateFinishedNoteAfterSealingStillRewrites() {
        let s = Stream()
        s.started()
        s.user("u0", "go")
        s.activityStarted("a1", "Booting the macOS VM…", settled: "Booted the macOS VM.")
        s.turn()
        for i in 0..<12 {
            s.user("u\(i + 1)", "more")
            s.textFinal("m\(i)", "ok")
            s.turn()
        }
        s.activityFinished("a1", "Couldn't boot the macOS VM.")
        IncrementalTranscriptProjectionTests().assertEquivalent(s.events)
        #expect(Self.noteTexts(TranscriptProjection.items(s.events)) == ["Couldn't boot the macOS VM."])
    }

    // MARK: - Wire

    @Test func activityRoundTripsAndStaysOffPlainNotes() throws {
        let started = NoteEvent.activityStarted(
            id: "x", text: "Killing the Linux VM…", settledText: "Killed the Linux VM.", icon: "trash",
            narratesTool: true)
        let decoded = try JSONDecoder().decode(NoteEvent.self, from: JSONEncoder().encode(started))
        #expect(decoded == started)
        let plain = try JSONEncoder().encode(NoteEvent(text: "Lock acquired on a.swift."))
        #expect(!String(decoding: plain, as: UTF8.self).contains("activity"))
        #expect(started.settled().text == "Killed the Linux VM.")
        #expect(started.settled().narratesTool)
    }

    // MARK: - Every in-progress line is an activity line

    /// The guarantee's backstop: a transcript note whose text reads as in progress — a trailing
    /// "…" or a leading "-ing" verb — must be an activity line (`NoteActivity`), or it can sit in
    /// the record in present tense forever. New progress lines go through
    /// `ClaudeCodeBackend.beginActivity` / `SessionController.note(activity:)`; this scan catches
    /// one written as a plain note. Lock-wait notes (`lockEvent: true`) are exempt: they're
    /// structured lock-state records whose own "Lock acquired" note reports the outcome, and they
    /// fold onto the edit's card as state rather than text.
    @Test func inProgressNotesInSourcesAreActivityLines() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sources = root.appendingPathComponent("Sources")
        guard let walker = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        else { Issue.record("no Sources directory at \(sources.path)"); return }
        var offenders: [String] = []
        var scannedCalls = 0
        for case let url as URL in walker where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            for call in NoteCallScanner.calls(in: text) {
                scannedCalls += 1
                guard NoteCallScanner.readsInProgress(call.literalText),
                      !call.arguments.contains("activity"),
                      !call.arguments.contains("lockEvent: true")
                else { continue }
                let relative = url.path.replacingOccurrences(of: root.path + "/", with: "")
                offenders.append("\(relative):\(call.line): \(call.literalText)")
            }
        }
        #expect(scannedCalls > 20, "the scanner found suspiciously few note call sites")
        #expect(offenders.isEmpty, "in-progress notes without an activity line:\n\(offenders.joined(separator: "\n"))")
    }
}

extension IncrementalTranscriptProjectionTests.Stream {
    func activityStarted(_ id: String, _ text: String, settled: String, narratesTool: Bool = false) {
        add(.note(.activityStarted(
            id: id, text: text, settledText: settled, icon: "hourglass", narratesTool: narratesTool)))
    }

    func activityFinished(_ id: String, _ text: String, vmMonitor: Bool = false) {
        add(.note(NoteEvent(
            text: text, vmMonitor: vmMonitor, activity: NoteActivity(id: id, phase: .finished))))
    }
}

/// A small Swift lexer for the lint above: finds `NoteEvent(` and `.note(` call sites and returns
/// each call's argument text plus the concatenated text of its own string literals (interpolations
/// replaced by `\u{FFFC}`), skipping comments and minding parens and quotes inside literals.
enum NoteCallScanner {
    struct Call {
        let line: Int
        let arguments: String
        let literalText: String
    }

    static let placeholder: Character = "\u{FFFC}"

    static func calls(in source: String) -> [Call] {
        let chars = Array(source)
        var calls: [Call] = []
        // Line numbers, counted forward as the scan advances (call sites arrive in order).
        var countedTo = 0
        var line = 1
        func lineAt(_ index: Int) -> Int {
            while countedTo < index {
                if chars[countedTo] == "\n" { line += 1 }
                countedTo += 1
            }
            return line
        }
        var i = 0
        while i < chars.count {
            if chars[i] == "/", i + 1 < chars.count, chars[i + 1] == "/" {
                while i < chars.count, chars[i] != "\n" { i += 1 }
                continue
            }
            if chars[i] == "\"" {
                i = skipLiteral(chars, from: i).end
                continue
            }
            guard let open = callOpen(chars, at: i) else {
                i += 1
                continue
            }
            // Walk the argument list; the first argument's own literals (depth 1, before the first
            // top-level comma) are the note's text — `NoteEvent(text:…)` and `.note("…", …)` alike.
            var depth = 0
            var j = open
            var literal = ""
            var inFirstArgument = true
            while j < chars.count {
                if chars[j] == "\"" {
                    let skipped = skipLiteral(chars, from: j)
                    if depth == 1, inFirstArgument { literal += skipped.text }
                    j = skipped.end
                    continue
                }
                if chars[j] == ",", depth == 1 { inFirstArgument = false }
                if chars[j] == "(" { depth += 1 }
                if chars[j] == ")" {
                    depth -= 1
                    if depth == 0 { break }
                }
                j += 1
            }
            calls.append(Call(
                line: lineAt(i), arguments: String(chars[open..<min(j, chars.count)]),
                literalText: literal))
            // Resume just inside the call, so a nested `.note(NoteEvent(…))` is scanned too.
            i = open + 1
        }
        return calls
    }

    /// Whether a note's text reads as in-progress: a trailing ellipsis, or a leading "-ing" verb
    /// (after any interpolated prefix like `NoteEvent.autoshipPrefix`).
    static func readsInProgress(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasSuffix("…") { return true }
        var body = Substring(trimmed)
        while let first = body.first, first == placeholder || first == " " || first == ":" {
            body = body.dropFirst()
        }
        let firstWord = body.prefix { $0.isLetter || $0 == "-" }.lowercased()
        return firstWord.count > 4 && firstWord.hasSuffix("ing") && !firstWord.hasSuffix("thing")
    }

    /// The index of the `(` opening a note call that starts at `i`, or nil. Matches `NoteEvent(`
    /// and a `.note(` call — not a `case .note(` pattern or the unrelated `recorder?.note(` /
    /// `networkActivity.note(` logs.
    private static func callOpen(_ chars: [Character], at i: Int) -> Int? {
        func matches(_ token: String) -> Bool {
            let t = Array(token)
            return i + t.count <= chars.count && Array(chars[i..<i + t.count]) == t
        }
        if matches("NoteEvent("), i == 0 || !(chars[i - 1].isLetter || chars[i - 1].isNumber) {
            return i + "NoteEvent".count
        }
        if matches(".note(") {
            let before = String(chars[max(0, i - 24)..<i])
            for excluded in ["case ", "recorder?", "recorder", "networkActivity"]
            where before.hasSuffix(excluded) {
                return nil
            }
            return i + ".note".count
        }
        return nil
    }

    /// Skip the string literal opening at `start` (single-line or `"""`): the index just past it,
    /// and its text with each interpolation as a placeholder.
    private static func skipLiteral(_ chars: [Character], from start: Int) -> (end: Int, text: String) {
        var text = ""
        let multiline = start + 2 < chars.count && chars[start + 1] == "\"" && chars[start + 2] == "\""
        var i = start + (multiline ? 3 : 1)
        while i < chars.count {
            let c = chars[i]
            if c == "\\", i + 1 < chars.count {
                if chars[i + 1] == "(" {
                    // Interpolation: skip to its balancing paren, minding nested literals.
                    var depth = 1
                    var k = i + 2
                    while k < chars.count, depth > 0 {
                        if chars[k] == "\"" {
                            k = skipLiteral(chars, from: k).end
                            continue
                        }
                        if chars[k] == "(" { depth += 1 }
                        if chars[k] == ")" { depth -= 1 }
                        k += 1
                    }
                    text.append(placeholder)
                    i = k
                    continue
                }
                if chars[i + 1] != "\n" { text.append(chars[i + 1]) }  // `\` + newline continues
                i += 2
                continue
            }
            if multiline {
                if c == "\"", i + 2 < chars.count, chars[i + 1] == "\"", chars[i + 2] == "\"" {
                    return (i + 3, text)
                }
            } else if c == "\"" {
                return (i + 1, text)
            }
            text.append(c)
            i += 1
        }
        return (i, text)
    }
}

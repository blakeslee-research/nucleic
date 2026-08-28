import Foundation
import Testing
import HydrangeaProtocol

@testable import HydrangeaRemoteProjection

/// How a tool call names itself, summarises its input, and reports its result. All three used to
/// fall through to `compactSummary`, whose object branch lists an input's *key names* — which is
/// why a failed host build rendered, in full, as "exit_code, stderr, stdout".
@Suite struct ToolPresentationTests {

    // MARK: - Sandbox exec envelope

    /// The plain structured envelope.
    @Test func readsTheExecEnvelope() {
        let result = JSONValue.object([
            "exit_code": .number(1),
            "stdout": .string("building…"),
            "stderr": .string("error: no such module 'AppKit'"),
        ])
        let exec = SandboxExecResult(result)
        #expect(exec?.exitCode == 1)
        #expect(exec?.succeeded == false)
        #expect(exec?.stdout == "building…")
        #expect(exec?.stderr == "error: no such module 'AppKit'")
    }

    /// The same envelope as an MCP tool actually delivers it — JSON text inside a content array.
    /// Missing this is what put the key names on screen instead of the compiler's error.
    @Test func unwrapsTheEnvelopeFromAnMCPContentArray() throws {
        let payload = #"{"exit_code":0,"stdout":"Build complete!","stderr":""}"#
        let result = JSONValue.array([.object(["type": .string("text"), "text": .string(payload)])])
        let exec = try #require(SandboxExecResult(result))
        #expect(exec.succeeded)
        #expect(exec.stdout == "Build complete!")
        #expect(exec.stderr.isEmpty)
    }

    /// A quiet, successful command still reports *that* it succeeded rather than reading as a
    /// tool that returned nothing.
    @Test func silentSuccessIsStillAnEnvelope() {
        let exec = SandboxExecResult(.object([
            "exit_code": .number(0), "stdout": .string("\n"), "stderr": .string(""),
        ]))
        #expect(exec?.isEmpty == true)
        #expect(exec?.succeeded == true)
    }

    /// Some bridges stringify the exit code; that shouldn't drop the whole card back to the
    /// key-name rendering.
    @Test func toleratesAStringifiedExitCode() {
        #expect(SandboxExecResult(.object(["exit_code": .string("127")]))?.exitCode == 127)
    }

    /// Anything without an `exit_code` is not this envelope and must keep the ordinary result
    /// rendering — a `Read`'s file contents are not a command's output.
    @Test func nonExecResultsAreNotEnvelopes() {
        #expect(SandboxExecResult(.string("file contents")) == nil)
        #expect(SandboxExecResult(.object(["ok": .bool(true), "output": .string("done")])) == nil)
        #expect(SandboxExecResult(.array([.string("a")])) == nil)
        #expect(SandboxExecResult(.null) == nil)
    }

    // MARK: - Display names

    /// A third-party MCP tool has no entry in the sandbox display table, so its wire name used to
    /// land in the transcript verbatim.
    @Test func prettifiesUnknownMCPWireNames() {
        #expect(ToolDisplayName.prettify("mcp__github__create_issue") == "Create issue")
        #expect(ToolDisplayName.prettify("mcp__nucleic__linux_vm_exec") == "Linux vm exec")
        #expect(ToolDisplayName.prettify("mcp__srv__run") == "Run")
    }

    /// Native tool names already read fine, and re-casing them would only fight their own
    /// convention — `WebFetch` must not become "Webfetch".
    @Test func nativeToolNamesPassThrough() {
        for name in ["Read", "WebFetch", "TodoWrite", "Bash"] {
            #expect(ToolDisplayName.prettify(name) == name)
        }
    }

    /// A malformed wire name is left alone rather than prettified into something misleading.
    @Test func malformedWireNamesPassThrough() {
        #expect(ToolDisplayName.prettify("mcp__nosuffix") == "mcp__nosuffix")
        #expect(ToolDisplayName.prettify("mcp__server__") == "mcp__server__")
    }

    // MARK: - Input gist

    /// The identifying field wins, whatever else the input carries.
    @Test func gistLeadsWithTheIdentifyingField() {
        #expect(ToolDetail.gist(.object([
            "command": .string("swift build"), "timeout": .number(120),
        ])) == "swift build")
        #expect(ToolDetail.gist(.object([
            "file_path": .string("/tmp/a.swift"), "offset": .number(10),
        ])) == "/tmp/a.swift")
    }

    /// The case that motivates the fallback: an input with no field anyone wrote a rule for still
    /// says what it's doing, instead of listing its keys.
    @Test func unrecognisedInputsShowValuesNotKeyNames() {
        let gist = ToolDetail.gist(.object([
            "issue": .number(42), "state": .string("closed"),
        ]))
        #expect(gist == "issue: 42 · state: closed")
    }

    /// When every field is a nested object or array there's no honest one-liner, so naming the
    /// fields is the best available — the full input is one tap away regardless.
    @Test func structuralInputsFallBackToFieldNames() {
        let gist = ToolDetail.gist(.object([
            "questions": .array([.object(["q": .string("?")])]),
            "config": .object(["a": .number(1)]),
        ]))
        #expect(gist == "config, questions")
    }

    /// A multi-line prompt can't smuggle a newline into a row laid out as one line, nor stretch it.
    @Test func gistIsAlwaysOneBoundedLine() {
        let gist = ToolDetail.gist(.object(["prompt": .string("first line\nsecond line")]))
        #expect(gist == "first line second line")

        let long = ToolDetail.gist(.string(String(repeating: "x", count: 500)))
        #expect(long.count == 160)
        #expect(long.hasSuffix("…"))
    }

    // MARK: - Result text

    /// The other half of the "[1 items]" bug: a result delivered as an MCP content array is the
    /// text inside it, not a count of the wrapper's elements.
    @Test func resultTextUnwrapsContentArrays() {
        let result = JSONValue.array([
            .object(["type": .string("text"), "text": .string("line one")]),
            .object(["type": .string("text"), "text": .string("line two")]),
        ])
        #expect(result.resultText == "line one\nline two")
        #expect(result.compactSummary == "[2 items]")  // the projection's gist, deliberately unchanged
    }

    @Test func resultTextOfNullIsEmpty() {
        #expect(JSONValue.null.resultText.isEmpty)
    }
}

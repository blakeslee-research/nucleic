import Testing

@testable import NucleicCore

/// `CommandSummary` turns a non-git command (argv or raw line) into a labeled, categorized,
/// glyphed op for the Control panel's command feed — the non-git analogue of `GitCommandSummary`.
@Suite struct CommandSummaryTests {
    @Test func classifiesCommonReadAndSearchCommands() {
        let grep = CommandSummary.classify(argv: ["grep", "-rn", "TODO", "src"])
        #expect(grep?.command == "grep")
        #expect(grep?.category == "search")
        #expect(grep?.label == #"Search for "TODO""#)
        #expect(grep?.isMutating == false)
        #expect(grep?.recognized == true)

        let cat = CommandSummary.classify(argv: ["cat", "src/main.swift"])
        #expect(cat?.category == "read")
        #expect(cat?.label == "Read src/main.swift")

        let find = CommandSummary.classify(argv: ["find", ".", "-name", "*.swift"])
        #expect(find?.category == "search")
        #expect(find?.label == #"Find files matching "*.swift""#)

        let ls = CommandSummary.classify(argv: ["ls", "-la", "Sources"])
        #expect(ls?.category == "list")
        #expect(ls?.label == "List Sources")
    }

    @Test func classifiesDestructiveAndBuildCommands() {
        // A recursive/forced rm is flagged mutating with its dangerous flags named.
        let rm = CommandSummary.classify(argv: ["rm", "-rf", "build"])
        #expect(rm?.category == "delete")
        #expect(rm?.isMutating == true)
        #expect(rm?.label == "Delete build (recursive, forced)")

        // Build/run tools (covered by the tracer, not shimmed) still classify.
        let npm = CommandSummary.classify(argv: ["npm", "install"])
        #expect(npm?.category == "build")
        #expect(npm?.isMutating == true)

        let py = CommandSummary.classify(argv: ["python3", "tool.py", "--flag"])
        #expect(py?.category == "run")
        #expect(py?.label == "Run tool.py (python3)")
    }

    @Test func unknownCommandGetsGenericFallback() {
        let op = CommandSummary.classify(argv: ["frobnicate", "--xyz", "target"])
        #expect(op?.command == "frobnicate")
        #expect(op?.category == "other")
        #expect(op?.recognized == false)
        #expect(op?.label.hasPrefix("Run frobnicate") == true)

        // Empty argv is the only nil case.
        #expect(CommandSummary.classify(argv: []) == nil)
    }

}

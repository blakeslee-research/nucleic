// Round 6i, part K, writer K-W0 (`h3-6i-partk-plan.md` section 3 and section 5 "K-W0"; report
// `.orchestra-notes/h3-6i-partk-w0.md`): the shared host-write helpers of `HostWriteSafety.swift` and part K's texts.
// Every test works in a throwaway scratch folder named `nucleic-tests-6ik0-<8 hex>` under `NSTemporaryDirectory()`
// (resolved with `realpath`, removed in `defer`), with an injected trust snapshot; never the real home, the real data root
// or the real control base (the suite also carries `.hostGitTestTrust`, which installs the process guards and a scratch
// data root). The proof of each test is a value, an error case or the entries of a folder, never the elapsed time; the one
// bounded wait is part K's FIFO watchdog (section 5). Each test names the one edit that makes it fail, or says "Pin".
#if DEBUG && !os(Windows)
import Foundation
import Synchronization
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6i (part K, K-W0): host-write helpers and texts", .serialized, .hostGitTestTrust)
struct HostWriteSafetyRoundSixIKTests {
    // MARK: (a) AgentWritableFolders

    /// A root listed in one `/private` spelling holds the path asked in the other spelling, both ways, for a folder that
    /// does not exist (pure: works on Linux and macOS); a real scratch root listed by `realpath` holds the path asked in
    /// `NSTemporaryDirectory()`'s spelling and in Foundation's.
    /// Revert (k-twins): HostWriteSafety.swift `AgentWritableFolders.spellings(of:trust:)`, step 5 removed (the line
    /// `for spelling in base { if let twin = privateTwin(of: spelling) { add(twin) } }`): with the root `/tmp/<name>`,
    /// `/private/tmp/<name>/a` is then outside on both platforms (no file exists, so neither the walk nor `realpath` nor
    /// Foundation drops `/private`), and on Linux `/tmp/<name>/a` is outside the root `/private/tmp/<name>` as well.
    @Test func bothSpellingsOfAFolderAreInside() throws {
        let hex = ikHex()
        let name = "nucleic-tests-6ik0-" + hex
        let privateRoot = ikTrust(["/private/tmp/" + name])
        HostGitTrust.$override.withValue(privateRoot) {
            #expect(AgentWritableFolders.contains("/tmp/\(name)/a", trust: privateRoot))
            #expect(AgentWritableFolders.contains("/private/tmp/\(name)/a", trust: privateRoot))
            #expect(!AgentWritableFolders.contains("/tmp/elsewhere-\(hex)", trust: privateRoot))
        }
        let shortRoot = ikTrust(["/tmp/" + name])
        HostGitTrust.$override.withValue(shortRoot) {
            #expect(AgentWritableFolders.contains("/private/tmp/\(name)/a", trust: shortRoot))
            #expect(AgentWritableFolders.contains("/tmp/\(name)/a", trust: shortRoot))
            #expect(!AgentWritableFolders.contains("/private/tmp/elsewhere-\(hex)", trust: shortRoot))
            let asked = AgentWritableFolders.spellings(of: "/private/tmp/\(name)/a", trust: shortRoot) ?? []
            #expect(asked.contains { HostPathBytes.same($0, "/tmp/\(name)/a") }, "\(asked)")
        }

        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let realRoot = ikTrust([scratch.root])
        HostGitTrust.$override.withValue(realRoot) {
            #expect(AgentWritableFolders.contains(scratch.given + "/x", trust: realRoot), "\(scratch.given)")
            #expect(AgentWritableFolders.contains(GitWorktreeManager.canonical(scratch.given) + "/x", trust: realRoot))
            #expect(AgentWritableFolders.contains(scratch.root, trust: realRoot))
        }
    }

    /// `<agent>/w` is a link an agent made to an outside folder O, and `<scratch>/alias` is the user's link to the agent
    /// root (above the root, so the walk follows it). The path through the alias is lexically outside the root and every
    /// resolved spelling of it lies in O; only the walk sees the link below the root, and its nil answer means "inside".
    /// `<agent>/w/x` (lexically inside) is a pin; `O/x` is outside.
    /// Revert (k-nil): HostWriteSafety.swift `AgentWritableFolders.spellings(of:trust:)`, step 2's
    /// `guard let walked = HostGitLocationResolver.linkFreePath(lexical, trust: trust) else { return nil }` changed to skip
    /// that spelling (`let walked = …` optional, added only when not nil): `contains(<scratch>/alias/w/x)` is then false.
    @Test func aFolderBehindALinkCountsAsInside() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createSymbolicLink(atPath: agent + "/w", withDestinationPath: outside)
        try FileManager.default.createSymbolicLink(atPath: scratch.path("alias"), withDestinationPath: agent)
        let trust = ikTrust([agent])
        HostGitTrust.$override.withValue(trust) {
            #expect(AgentWritableFolders.contains(scratch.path("alias") + "/w/x", trust: trust))
            #expect(AgentWritableFolders.spellings(of: scratch.path("alias") + "/w/x", trust: trust) == nil)
            #expect(AgentWritableFolders.contains(agent + "/w/x", trust: trust))
            #expect(!AgentWritableFolders.contains(outside + "/x", trust: trust))
            #expect(!AgentWritableFolders.contains(outside, trust: trust))
        }
    }

    /// A path that has no lexical, absolute form is "inside": empty, relative, holding a NUL, climbing above `/`. Pin.
    @Test func anUnreadablePathCountsAsInside() {
        let trust = ikTrust(["/nucleic-tests-6ik0-" + ikHex()])
        HostGitTrust.$override.withValue(trust) {
            for path in ["", "relative", "relative/x", "/a\u{0}b", "/a/../.."] {
                #expect(AgentWritableFolders.contains(path, trust: trust), "\(Array(path.utf8))")
                #expect(AgentWritableFolders.spellings(of: path, trust: trust) == nil, "\(Array(path.utf8))")
            }
        }
    }

    // MARK: (b) HeldFolders

    /// `HeldFolders.open` refuses a link below a root (`.notPlain`), answers `.missing` for a missing folder without
    /// `creatingMode`, and makes and holds it with one (its identity is the folder's `stat`); the child forms refuse the
    /// link the same way and make or open real folders. Pin.
    @Test func heldFolderOpenRefusesALinkBelowARoot() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createSymbolicLink(atPath: agent + "/w", withDestinationPath: outside)
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            #expect(ikFailure { try HeldFolders.open(agent + "/w", trust: trust) } == .notPlain)
            #expect(ikFailure { try HeldFolders.open(agent + "/w/below", creatingMode: 0o755, trust: trust) } == .notPlain)
            #expect(ikFailure { try HeldFolders.open(agent + "/missing", trust: trust) } == .missing)
            #expect(ikKind(agent + "/missing") == nil)
            #expect(ikFailure { try HeldFolders.open("relative/x", trust: trust) } == .notPlain)

            let made = try HeldFolders.open(agent + "/made/deeper", creatingMode: 0o755, trust: trust)
            #expect(HostPathBytes.same(made.path, agent + "/made/deeper"))
            #expect(ikKind(agent + "/made/deeper") == S_IFDIR)
            #expect(made.identity == ikIdentity(agent + "/made/deeper"))

            let held = try HeldFolders.open(agent, trust: trust)
            #expect(held.identity == ikIdentity(agent))
            #expect(ikFailure { try HeldFolders.openOrMakeChild(named: "w", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openOrMakeChild(named: "..", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openChild(named: "w", in: held) } == .notPlain)
            #expect(ikFailure { try HeldFolders.openChild(named: "nope", in: held) } == .missing)
            let kid = try HeldFolders.openOrMakeChild(named: "kid", in: held)
            #expect(HostPathBytes.same(kid.path, agent + "/kid"))
            #expect(kid.identity == ikIdentity(agent + "/kid"))
            let again = try HeldFolders.openChild(named: "kid", in: held)
            #expect(again.identity == kid.identity)
            #expect(try FileManager.default.contentsOfDirectory(atPath: outside).isEmpty, "made through the link")
        }
    }

    // MARK: (c) HeldFolderFiles and OpenedSourceFile

    /// A dangling link, a FIFO and a file already at the name: each create throws `.exists`; the link is still a link
    /// and its target was not created, the file is unchanged, no temporary entry is left. A new name is created with the
    /// contents and the exact mode (`fchmod`, not narrowed by the umask).
    /// Revert (k-excl): HostWriteSafety.swift `HeldFolderFiles.create`, step 5's `HostGitDescriptorFiles.renameExclusive(
    /// named: temporary, in: folder.descriptor, to: name, in: folder.descriptor)` replaced by
    /// `renameat(folder.descriptor, temporary, folder.descriptor, name)`: the link, the FIFO and the file are replaced.
    @Test func aCreateNeverReplacesAnEntry() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        try FileManager.default.createSymbolicLink(atPath: agent + "/n1", withDestinationPath: outside + "/n1-target")
        #expect(mkfifo(agent + "/n2", 0o600) == 0)
        try Data("keep".utf8).write(to: URL(fileURLWithPath: agent + "/n3"))
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            for name in ["n1", "n2", "n3"] {
                let result = ikFailure {
                    try HeldFolderFiles.createExclusive(named: name, in: held, contents: Data("new".utf8))
                }
                #expect(result == .exists, "\(name)")
            }
            #expect(ikKind(agent + "/n1") == S_IFLNK, "the planted link was replaced")
            #expect(ikKind(outside + "/n1-target") == nil, "written through the link")
            #expect(ikKind(agent + "/n2") == S_IFIFO, "the FIFO was replaced")
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/n3")) == Data("keep".utf8))
            #expect(ikTemporaries(agent).isEmpty, "\(ikTemporaries(agent))")

            #expect(ikFailure {
                try HeldFolderFiles.createExclusive(named: "a/b", in: held, contents: Data("new".utf8))
            } == .notPlain)
            try HeldFolderFiles.createExclusive(named: "fresh", in: held, contents: Data("new".utf8), mode: 0o640)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/fresh")) == Data("new".utf8))
            #expect(ikKind(agent + "/fresh") == S_IFREG)
            #expect(ikPermissions(agent + "/fresh") == 0o640)
            #expect(ikTemporaries(agent).isEmpty, "\(ikTemporaries(agent))")
        }
    }

    /// A write that fails (ENOSPC injected) throws `.failed(ENOSPC)` and leaves neither the name nor a temporary entry,
    /// for both forms of the create.
    /// Revert (k-temp): HostWriteSafety.swift `HeldFolderFiles.create`, step 6's line
    /// `if !installed { _ = unlinkat(folder.descriptor, temporary, 0) }` removed: a `.nucleic-new-…` entry is left.
    @Test func aFailedWriteLeavesNothing() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.txt")
        try Data("source".utf8).write(to: URL(fileURLWithPath: sourcePath))
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            let fromContents = HeldFolderFiles.$testWriteFailure.withValue(ENOSPC) {
                ikFailure { try HeldFolderFiles.createExclusive(named: "f", in: held, contents: Data("x".utf8)) }
            }
            #expect(fromContents == .failed(ENOSPC))
            let fromSource = HeldFolderFiles.$testWriteFailure.withValue(ENOSPC) {
                ikFailure { try HeldFolderFiles.createExclusive(named: "g", in: held, copyingFrom: source, mode: 0o600) }
            }
            #expect(fromSource == .failed(ENOSPC))
            #expect(ikKind(agent + "/f") == nil)
            #expect(ikKind(agent + "/g") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: agent).isEmpty)
        }
    }

    /// A copy of a 3 MiB source (three chunks) from a task that is already cancelled throws `.cancelled` and leaves
    /// nothing in the folder.
    /// Revert (k-cancel): HostWriteSafety.swift `HeldFolderFiles.createExclusive(named:in:copyingFrom:mode:)`, the
    /// per-chunk line `if Task.isCancelled { throw HostFileFailure.cancelled }` removed: the copy completes (nil, and `c`
    /// exists).
    @Test func aCancelledCopyLeavesNothing0() async throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let sourcePath = scratch.path("source.bin")
        try Data(repeating: 0x5A, count: 3 << 20).write(to: URL(fileURLWithPath: sourcePath))
        let trust = ikTrust([agent])
        try await HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            let source = try OpenedSourceFile.open(sourcePath)
            #expect(source.byteCount == 3 << 20)
            let task = Task { () -> HostFileFailure? in
                withUnsafeCurrentTask { $0?.cancel() }
                return ikFailure {
                    try HeldFolderFiles.createExclusive(named: "c", in: held, copyingFrom: source, mode: 0o644)
                }
            }
            let result = await task.value
            #expect(result == .cancelled)
            #expect(ikKind(agent + "/c") == nil)
            #expect(try FileManager.default.contentsOfDirectory(atPath: agent).isEmpty)
        }
    }

    /// The source is opened once: replaced by a rename after the open (9 bytes now), the copy still has the 5 bytes of
    /// the opened file; a source that grows after the open (4 bytes appended) is copied up to its size at the open.
    /// Revert (k-once): HostWriteSafety.swift `HeldFolderFiles.createExclusive(named:in:copyingFrom:mode:)` re-opens the
    /// source by path (`open(source.realPath, O_RDONLY)`, read from that descriptor instead of `source.descriptor`): the
    /// first copy is then `abcde`.
    @Test func aSourceIsReadOnceAndBounded() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)

            let replaced = scratch.path("source.txt")
            try Data("12345".utf8).write(to: URL(fileURLWithPath: replaced))
            let first = try OpenedSourceFile.open(replaced)
            #expect(first.byteCount == 5)
            #expect(HostPathBytes.same(first.realPath, replaced), "\(first.realPath)")
            let next = scratch.path("source.next")
            try Data("abcdefghi".utf8).write(to: URL(fileURLWithPath: next))
            #expect(rename(next, replaced) == 0)
            let copiedFirst = try HeldFolderFiles.createExclusive(
                named: "copy1", in: held, copyingFrom: first, mode: first.mode)
            #expect(copiedFirst == 5)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/copy1")) == Data("12345".utf8))

            let grows = scratch.path("grows.txt")
            try Data("12345".utf8).write(to: URL(fileURLWithPath: grows))
            let second = try OpenedSourceFile.open(grows)
            let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: grows))
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: Data("6789".utf8))
            try handle.close()
            let copiedSecond = try HeldFolderFiles.createExclusive(
                named: "copy2", in: held, copyingFrom: second, mode: 0o600)
            #expect(copiedSecond == 5)
            #expect(try Data(contentsOf: URL(fileURLWithPath: agent + "/copy2")) == Data("12345".utf8))
            #expect(ikFailure { try OpenedSourceFile.open(scratch.path("absent")) } == .missing)
        }
    }

    // MARK: (c) and (d): FIFOs

    /// A FIFO as the source of a copy, and a FIFO read by `SmallFileReads` with a final link allowed, are refused
    /// (`.notRegular`) without waiting for a writer: part K's FIFO watchdog (section 5) finds no reader left 5 s later.
    /// Revert (k-nonblock): HostWriteSafety.swift `SmallFileReads.readRegularFile(named:in:limit:finalLinkAllowed:)`,
    /// `O_NONBLOCK` dropped from the follow-mode `openat(folder.descriptor, name, O_RDONLY | O_NONBLOCK | O_CLOEXEC |
    /// O_NOCTTY)`: the reader blocks until the watchdog opens the writer end (the test still ends), and `firedRead` is
    /// true. (The same edit in `HostWriteCalls.openFollowingNonBlocking` makes `firedOpen` true.)
    @Test(.timeLimit(.minutes(2))) func aFifoIsRefusedWithoutBlocking() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let sourceFifo = scratch.path("pipe")
            #expect(mkfifo(sourceFifo, 0o600) == 0)
            var openResult: HostFileFailure?
            let firedOpen = ikFifoWatchdogFired(sourceFifo) {
                openResult = ikFailure { try OpenedSourceFile.open(sourceFifo) }
            }
            #expect(openResult == .notRegular)
            #expect(!firedOpen, "the source open waited for a writer")

            let held = try HeldFolders.open(agent, trust: trust)
            #expect(mkfifo(agent + "/pipe2", 0o600) == 0)
            var readResult: HostFileFailure?
            let firedRead = ikFifoWatchdogFired(agent + "/pipe2") {
                readResult = ikFailure {
                    try SmallFileReads.readRegularFile(named: "pipe2", in: held, limit: 1024, finalLinkAllowed: true)
                }
            }
            #expect(readResult == .notRegular)
            #expect(!firedRead, "the follow-mode read waited for a writer")
            #expect(!SmallFileReads.regularFileExists(named: "pipe2", in: held, finalLinkAllowed: true))
        }
    }

    // MARK: (d) SmallFileReads

    /// A final link `m -> real.txt`: refused (`.notPlain`) when no final link is allowed, read when one is; a 2 MiB file
    /// with a 1 MiB limit is `.tooLarge` in both modes; the `inFolder:` form reads through `HeldFolders.open`;
    /// `regularFileExists` follows the same rule. Pin.
    @Test func aFinalLinkIsRefusedOnlyWhenAsked() throws {
        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        try Data("hello".utf8).write(to: URL(fileURLWithPath: agent + "/real.txt"))
        try FileManager.default.createSymbolicLink(atPath: agent + "/m", withDestinationPath: "real.txt")
        try Data(count: 2 << 20).write(to: URL(fileURLWithPath: agent + "/big.bin"))
        let trust = ikTrust([agent])
        try HostGitTrust.$override.withValue(trust) {
            let held = try HeldFolders.open(agent, trust: trust)
            #expect(ikFailure {
                try SmallFileReads.readRegularFile(named: "m", in: held, limit: 1024, finalLinkAllowed: false)
            } == .notPlain)
            #expect(try SmallFileReads.readRegularFile(named: "m", in: held, limit: 1024, finalLinkAllowed: true)
                == Data("hello".utf8))
            for allowed in [false, true] {
                #expect(ikFailure {
                    try SmallFileReads.readRegularFile(named: "big.bin", in: held, limit: 1 << 20, finalLinkAllowed: allowed)
                } == .tooLarge, "\(allowed)")
                #expect(ikFailure {
                    try SmallFileReads.readRegularFile(named: "absent", in: held, limit: 1024, finalLinkAllowed: allowed)
                } == .missing, "\(allowed)")
            }
            #expect(try SmallFileReads.readRegularFile(
                named: "real.txt", inFolder: agent, limit: 1024, finalLinkAllowed: false, trust: trust) == Data("hello".utf8))
            #expect(ikFailure {
                try SmallFileReads.readRegularFile(
                    named: "real.txt", inFolder: agent + "/absent", limit: 1024, finalLinkAllowed: false, trust: trust)
            } == .missing)
            #expect(!SmallFileReads.regularFileExists(named: "m", in: held, finalLinkAllowed: false))
            #expect(SmallFileReads.regularFileExists(named: "m", in: held, finalLinkAllowed: true))
            #expect(SmallFileReads.regularFileExists(named: "real.txt", in: held, finalLinkAllowed: false))
            #expect(!SmallFileReads.regularFileExists(named: "absent", in: held, finalLinkAllowed: true))
        }
    }

    // MARK: (e) The decisions

    /// The truth table of `CopyArtifactGate.needsCard` (only `(auto, sandbox, hostExec)` = `(true, false, *)` and
    /// `(true, true, true)` answer false), `BuildRunCaution` (nil/true/false → true/true/false; an empty path asks; a
    /// folder inside a root asks, one outside does not), and `ObsidianDirectFiles.allowed`.
    /// Revert (k-gate): HostWriteSafety.swift `CopyArtifactGate.needsCard`, the D-K2 line
    /// `return runsInSandbox && !hostExecAllowed` replaced by `return false`: the row `(true, true, false)` answers false.
    /// Revert (k-askbuild): HostWriteSafety.swift `BuildRunCaution.needsConfirmation(workingDirectory:)` body → `false`:
    /// the empty path and `<agent>/w` answer false.
    @Test func theDecisionsAreAsPlanned() throws {
        let rows: [(auto: Bool, sandbox: Bool, hostExec: Bool, card: Bool)] = [
            (false, false, false, true),
            (false, false, true, true),
            (false, true, false, true),
            (false, true, true, true),
            (true, false, false, false),
            (true, false, true, false),
            (true, true, false, true),
            (true, true, true, false),
        ]
        for row in rows {
            #expect(
                CopyArtifactGate.needsCard(autoApprove: row.auto, runsInSandbox: row.sandbox, hostExecAllowed: row.hostExec)
                    == row.card, "\(row)")
        }
        #expect(BuildRunCaution.needsConfirmation(insideAgentWritableRoot: nil))
        #expect(BuildRunCaution.needsConfirmation(insideAgentWritableRoot: true))
        #expect(!BuildRunCaution.needsConfirmation(insideAgentWritableRoot: false))

        let scratch = try IKScratch()
        defer { scratch.cleanup() }
        let agent = try scratch.folder("agent")
        let outside = try scratch.folder("outside")
        let trust = ikTrust([agent])
        HostGitTrust.$override.withValue(trust) {
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: ""))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: agent + "/w"))
            #expect(BuildRunCaution.needsConfirmation(workingDirectory: agent))
            #expect(!BuildRunCaution.needsConfirmation(workingDirectory: outside))
            #expect(ObsidianDirectFiles.allowed(vaultPaths: [outside + "/vault"], trust: trust))
            #expect(!ObsidianDirectFiles.allowed(vaultPaths: [outside + "/vault", agent + "/vault"], trust: trust))
            #expect(!ObsidianDirectFiles.allowed(vaultPaths: [agent + "/vault"]))
        }
    }

    // MARK: Texts

    /// Every part K text (section 4) word for word, the generic rules of round 6h on them (no "terminal", no backticked
    /// span that is a command), and the bound of agent-written data. Pin (the texts' own proof is this test).
    @Test func newTextsArePinned() {
        #expect(HostWriteTexts.buildRunWarningTitle(kind: .build) == "Build on your Mac with this folder's own commands?")
        #expect(HostWriteTexts.buildRunWarningTitle(kind: .run) == "Run on your Mac with this folder's own commands?")
        // Round 6k (class T, W6-5, the owner's choice): M57'', "outside any sandbox".
        #expect(HostWriteTexts.buildRunWarningText(commandLabel: "make build") ==
            "Agents can change every file in this folder, including the files Build and Run take their commands from (such as Makefile or package.json) and the programs those commands start. Nucleic runs the command on your Mac, outside any sandbox, with your rights and with your Managed Git credential if you set one up. Continue only if you have looked at what agents changed in this folder.\n\nCommand (from the folder's own files): make build")
        #expect(HostWriteTexts.buildRunConfirmLabel(kind: .build) == "Build")
        #expect(HostWriteTexts.buildRunConfirmLabel(kind: .run) == "Run")
        #expect(HostWriteTexts.copyArtifactWorktreeNotPlain ==
            "This copy was not made: Nucleic could not open this chat's working folder as the folder it set up, so it cannot be sure where the file would land. Nothing was copied. Tell the user that copy_artifact refused because of the chat's working folder, and do not retry the call.")
        #expect(HostWriteTexts.copyArtifactCardTitle(name: "report.pdf") == "Copy artifact: report.pdf")
        #expect(HostWriteTexts.copyArtifactCancelled == "The copy was stopped before it finished; nothing was copied.")
        #expect(HostWriteTexts.attachmentFolderNotPlain ==
            "Nucleic didn't attach the files: in this chat's working folder, `.nucleic` or the `attachments` folder inside it is not a plain folder (it may be a link an agent made), so the files could land somewhere else. The message was sent without them. Ask the chat's agent to replace it with a plain folder, then attach the files again.")   // round 6j (class T): M62', no "in its sandbox"
        // Round 6j: M92, M93a-c and M94 (new), word for word.
        #expect(HostWriteTexts.attachmentWorktreeNotPlain ==
            "Nucleic didn't attach the files: this chat's working folder isn't the plain folder Nucleic set up (it may be reached through a link), so the files could land somewhere else. The message was sent without them. If an agent moved or replaced the chat's folder, ask it to put the folder back, then attach the files again.")
        #expect(HostWriteTexts.attachmentWorkingFolderMissing == "the working folder is missing")
        #expect(HostWriteTexts.attachmentNameTaken == "the file name was already taken")
        #expect(HostWriteTexts.attachmentNotCreated == "the attachment could not be created")
        #expect(HostWriteTexts.editorNotARegularFile == "This item isn't a regular file, so the editor doesn't open it.")
        #expect(HostWriteTexts.mcpFileNotPlain(folder: "/Users/u/project") ==
            "Nucleic didn't read `.mcp.json` in \u{201C}/Users/u/project\u{201D}: it is not a plain file Nucleic can read safely (it may be a link, a pipe or a folder, or larger than 1 MB), so its MCP servers are not offered. If an agent made it that way, ask the chat's agent to replace it with a plain file.")   // round 6j (class T): M63'
        #expect(HostWriteTexts.obsidianVaultInsideAgentFolder ==
            "Nucleic doesn't read or write this vault's files directly: the vault lies inside a folder agents can change, where Nucleic can't make sure a file stays inside the vault. Use the vault through the Nucleic Obsidian bridge while Obsidian is open, or ask the user to keep the vault outside the folders agents work in.")
        #expect(HostWriteTexts.hostExecSettingsCopyNote ==
            " While it is off, every copy_artifact request from a sandboxed chat (an agent copying one file from your Mac into its folder) asks you first, also in Auto.")   // round 6j (class T): M65'
        #expect(HostWriteTexts.projectHostExecCopyNote ==
            " While this is off, every copy_artifact request asks you first, also in Auto.")

        let all = [
            HostWriteTexts.buildRunWarningTitle(kind: .build), HostWriteTexts.buildRunWarningTitle(kind: .run),
            HostWriteTexts.buildRunWarningText(commandLabel: "make build"),
            HostWriteTexts.buildRunConfirmLabel(kind: .build), HostWriteTexts.buildRunConfirmLabel(kind: .run),
            HostWriteTexts.copyArtifactWorktreeNotPlain, HostWriteTexts.copyArtifactCardTitle(name: "report.pdf"),
            HostWriteTexts.copyArtifactCancelled, HostWriteTexts.attachmentFolderNotPlain,
            HostWriteTexts.mcpFileNotPlain(folder: "/Users/u/project"), HostWriteTexts.obsidianVaultInsideAgentFolder,
            HostWriteTexts.hostExecSettingsCopyNote, HostWriteTexts.projectHostExecCopyNote,
            HostWriteTexts.attachmentWorktreeNotPlain, HostWriteTexts.editorNotARegularFile,   // round 6j: M92, M94
        ]
        let commands = ["git", "rm ", "mv ", "cp ", "ln ", "chmod", "sudo", "cd "]
        for text in all {
            #expect(!text.lowercased().contains("terminal"), "\(text)")
            let pieces = text.split(separator: "`", omittingEmptySubsequences: false)
            for (index, piece) in pieces.enumerated() where index % 2 == 1 {
                for command in commands {
                    #expect(!piece.hasPrefix(command), "\(piece)")
                }
            }
        }

        #expect(HostWriteTexts.boundedData("a\nb", limit: 160) == "a b")
        #expect(HostWriteTexts.boundedData("a\tb\r\nc", limit: 160) == "a b c")
        let long = String(repeating: "x", count: 200)
        let bounded = HostWriteTexts.boundedData(long, limit: 160)
        #expect(bounded.count == 160)
        #expect(bounded.hasSuffix("\u{2026}"))
        #expect(bounded == String(repeating: "x", count: 159) + "\u{2026}")
        #expect(HostWriteTexts.boundedData(String(repeating: "y", count: 160), limit: 160) == String(repeating: "y", count: 160))
        #expect(HostWriteTexts.buildRunWarningText(commandLabel: long).hasSuffix(
            "Command (from the folder's own files): " + String(repeating: "x", count: 159) + "\u{2026}"))
        #expect(HostWriteTexts.copyArtifactCardTitle(name: String(repeating: "n", count: 100))
            == "Copy artifact: " + String(repeating: "n", count: 79) + "\u{2026}")
    }
}

// MARK: - Helpers

/// Eight lower-case hex digits for a scratch name.
private func ikHex() -> String {
    String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
}

/// A trust snapshot whose only agent-writable roots are `roots`.
private func ikTrust(_ roots: [String]) -> HostGitTrustSnapshot {
    HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
}

/// The HostFileFailure `body` threw; nil when it returned; `.failed(Int32.min)` for any other error.
private func ikFailure<T>(_ body: () throws -> T) -> HostFileFailure? {
    do {
        _ = try body()
        return nil
    } catch let failure as HostFileFailure {
        return failure
    } catch {
        return .failed(Int32.min)
    }
}

/// The kind of the entry at `path` (`lstat`: a link is a link), or nil when there is none.
private func ikKind(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & S_IFMT
}

/// The permission bits of the entry at `path` (`lstat`), or nil.
private func ikPermissions(_ path: String) -> mode_t? {
    var info = stat()
    guard lstat(path, &info) == 0 else { return nil }
    return info.st_mode & 0o777
}

/// Device and inode of `path` (`stat`, links followed), or nil.
private func ikIdentity(_ path: String) -> SessionFileOpen.Identity? {
    var info = stat()
    guard stat(path, &info) == 0 else { return nil }
    return SessionFileOpen.Identity(info)
}

/// The temporary entries a create leaves behind in `folder`.
private func ikTemporaries(_ folder: String) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasPrefix(".nucleic-new-") }
}

/// Part K's FIFO watchdog (section 5): 5 s after the start, `open(fifo, O_WRONLY | O_NONBLOCK)`; it succeeds only while a
/// reader holds the FIFO open (or waits in its `open`), and then sets the flag and closes. `body` runs meanwhile; the
/// function then waits (bounded, 60 s) for the watchdog to have run and answers the flag.
private func ikFifoWatchdogFired(_ fifo: String, during body: () -> Void) -> Bool {
    let flag = IKWatchdogFlag()
    let ran = DispatchSemaphore(value: 0)
    DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
        let descriptor = open(fifo, O_WRONLY | O_NONBLOCK)
        if descriptor >= 0 {
            flag.fire()
            _ = close(descriptor)
        }
        ran.signal()
    }
    body()
    _ = ran.wait(timeout: .now() + 60)
    return flag.value
}

/// The watchdog's flag.
private final class IKWatchdogFlag: Sendable {
    private let fired = Mutex<Bool>(false)
    func fire() { fired.withLock { $0 = true } }
    var value: Bool { fired.withLock { $0 } }
}

private struct IKSetupFailure: Error {}

/// A scratch folder `nucleic-tests-6ik0-<8 hex>` under `NSTemporaryDirectory()`: `given` as made (on macOS the `/var/…`
/// spelling), `root` its `realpath` (on macOS `/private/var/…`). Removed by `cleanup`, only when its name is ours.
private struct IKScratch {
    let given: String
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6ik0-" + ikHex())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw IKSetupFailure() }
        defer { free(resolved) }
        given = made
        root = String(cString: resolved)
    }

    func path(_ name: String) -> String { root + "/" + name }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = path(name)
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard HostPathBytes.lastComponent(root).hasPrefix("nucleic-tests-6ik0-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif

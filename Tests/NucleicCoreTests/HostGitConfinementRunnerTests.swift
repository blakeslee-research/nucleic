#if DEBUG && os(macOS)
import Darwin
import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety
@testable import NucleicCore

// Host-git confinement, round SB1, writer SB1-A: the app's runner with the switch on and off, real git in controlled
// fixtures. Two kinds of helper stand behind it:
//   - the BUILT helper (`nucleic-git-sandbox`, product of the root package: `swift build --product nucleic-git-sandbox`, or the
//     environment variable `NUCLEIC_GIT_SANDBOX_HELPER`) for every test whose point is the operating system's refusal;
//   - a STAND-IN script that records what it was given (its class, `TMPDIR`, its descriptors) and then runs the command after
//     `--` without confinement, for every test whose point is the runner's wiring (the pipes, the cleanup of the area on every
//     path, the refusal when the helper fails). A stand-in never counts as evidence of confinement.
// A test that needs the built helper and cannot find it FAILS (it does not skip), so a missing product is never a green run.
//
// The switch is turned on only by `HostGitConfinementSwitch.$testOverride`; the state is a test instance (never `shared`);
// every folder is below a fresh temporary folder or the redirected control base; the 918-folder guard is untouched.
// Every planted-link test runs its switch-off control first: the same plant must write the outside sentinel, else the test
// fails with "control did not write".

/// What the spawn hooks saw, in order.
private final class SpawnLog: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [HostGitPreparedCommand] = []

    func add(_ command: HostGitPreparedCommand) { lock.withLock { all.append(command) } }
    var commands: [HostGitPreparedCommand] { lock.withLock { all } }

    /// The git argv of `command`: after the helper's prefix when it was wrapped.
    static func gitArguments(_ command: HostGitPreparedCommand) -> [String] {
        if command.executablePath.hasSuffix("/" + HostGitConfinementAdapter.helperName)
            || command.executablePath.hasSuffix("/standin-helper"),
           let inner = HostGitConfinement.unwrapped(command.arguments)
        {
            return inner
        }
        return command.arguments
    }

    /// git's verb in an argv that starts with `-c k=v` pairs and global options.
    static func verb(of arguments: [String]) -> String? {
        let takesValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env"]
        var index = 0
        while index < arguments.count, arguments[index].hasPrefix("-") {
            index += takesValue.contains(arguments[index]) ? 2 : 1
        }
        return index < arguments.count ? arguments[index] : nil
    }

    func commands(verb: String) -> [HostGitPreparedCommand] {
        commands.filter { Self.verb(of: Self.gitArguments($0)) == verb }
    }
}

private func gitSpawned(_ command: HostGitPreparedCommand) -> Bool {
    command.executablePath.hasSuffix("/git") || command.executablePath.contains("/standin-helper")
        || command.executablePath.hasSuffix("/" + HostGitConfinementAdapter.helperName)
}

// MARK: - helpers

private struct HelperNotBuilt: Error, CustomStringConvertible {
    var description: String {
        "the built helper was not found: run `swift build --product nucleic-git-sandbox` (or set NUCLEIC_GIT_SANDBOX_HELPER)"
    }
}

private func builtHelperPath() throws -> String {
    if let override = ProcessInfo.processInfo.environment["NUCLEIC_GIT_SANDBOX_HELPER"], !override.isEmpty,
       FileManager.default.isExecutableFile(atPath: override)
    {
        return override
    }
    var directory = Bundle.module.bundleURL.deletingLastPathComponent()
    for _ in 0..<8 {
        let candidate = directory.appendingPathComponent("nucleic-git-sandbox").path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        let parent = directory.deletingLastPathComponent()
        if parent.path == directory.path { break }
        directory = parent
    }
    throw HelperNotBuilt()
}

/// A folder of our own below the temporary folder (never the real home), removed by `remove()`.
private final class Scratch: @unchecked Sendable {
    let path: String

    init() throws {
        let temporary = (NSTemporaryDirectory() as NSString).resolvingSymlinksInPath
        path = (temporary as NSString).appendingPathComponent("nucleic-tests-sb1a-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() { try? FileManager.default.removeItem(atPath: path) }

    func folder(_ name: String) throws -> String {
        let made = path + "/" + name
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        return made
    }

    func read(_ relative: String) -> String? {
        try? String(contentsOfFile: path + "/" + relative, encoding: .utf8)
    }

    /// A stand-in helper: records its arguments' head, `TMPDIR` and open descriptors in `<scratch>/marks`, leaves a file in
    /// `TMPDIR`, then (by `<scratch>/marks/mode`) runs the command after `--`, fails as the real helper does (byte 71 on
    /// descriptor 3, exit 71), or sleeps. Returns its path.
    func standInHelper() throws -> String {
        let marks = try folder("marks")
        let folderPath = try folder("standin") + "/standin-helper"
        let script = """
        #!/bin/sh
        M="\(marks)"
        /bin/echo "$TMPDIR" > "$M/tmpdir"
        /bin/echo "$1 $2" >> "$M/class"
        /usr/bin/touch "$TMPDIR/junk" 2>/dev/null
        for n in 3 4 5 6; do [ -e /dev/fd/$n ] && printf '%s ' $n; done > "$M/fds"
        MODE=$(/bin/cat "$M/mode" 2>/dev/null)
        if [ "$MODE" = "fail71" ]; then printf 'G' >&3; exit 71; fi
        if [ "$MODE" = "sleep" ]; then /bin/echo started > "$M/started"; exec /bin/sleep 30; fi
        while [ "$1" != "--" ]; do shift; done
        shift
        exec "$@"
        """
        try script.write(toFile: folderPath, atomically: true, encoding: .utf8)
        chmod(folderPath, 0o755)
        return folderPath
    }

    func setMode(_ mode: String) throws {
        try mode.write(toFile: path + "/marks/mode", atomically: true, encoding: .utf8)
    }
}

/// One confined scope: a test state started on the test's data root, the switch on, the helper bound, a log capture.
private struct Confined {
    let state: HostGitConfinementState
    let helper: String
    let log: HostGitLogCapture
    let spawns = SpawnLog()

    /// `helper` is a real or stand-in helper. With `startState`, the state's self-test runs with it (a real helper must
    /// pass: the call then waits for `.available`); otherwise the state is started with no helper and `status` is forced.
    static func make(helper: String, selfTestsWithIt: Bool) async throws -> Confined {
        // The self-test runs the helper 12 times (six classes, two ways): on a loaded Mac the state's default wait of 10 s
        // and helper time limit have been exceeded (join round, run 1 of 3 of a heavily loaded Mac), which is not what these
        // tests are about. Seconds, not milliseconds, as the rules for timing in tests ask.
        var settings = HostGitConfinementState.Settings()
        settings.selfTestWait = .seconds(180)
        settings.helperTimeout = .seconds(60)
        let state = HostGitConfinementState(settings: settings)
        // The `.hostGitTestTrust` trait NAMES the scope's data folder and leaves its creation to the first git call; the
        // app's data folder exists long before the state starts. (A state started before its folder exists reports
        // `selfTestFailed` at once and runs the self-test again later: `HostGitConfinementStateTests`.) Made here, so
        // the order of a test's fixtures does not matter.
        try FileManager.default.createDirectory(at: NucleicPaths.dataRoot, withIntermediateDirectories: true)
        await state.start(
            dataRoot: NucleicPaths.dataRoot, helperPath: selfTestsWithIt ? helper : nil,
            agentWritableRoots: { HostGitTrust.current.agentWritableRoots })
        let waitStarted = ContinuousClock.now
        let status = await state.status()
        if selfTestsWithIt {
            // Measured, so a report can say what the self-test costs on a loaded Mac (12 helper runs).
            print("helper-selftest-wait-ms=\((ContinuousClock.now - waitStarted).components.seconds * 1000 + (ContinuousClock.now - waitStarted).components.attoseconds / 1_000_000_000_000_000)")
            try #require(status == .available, "the built helper's self-test: \(status)")
        }
        return Confined(state: state, helper: helper, log: HostGitLogCapture())
    }

    /// Runs `body` with the switch on (or off), this state and helper bound, and the spawn hooks recording.
    func scope<T: Sendable>(
        on: Bool = true, forced: HostGitConfinementStatus? = nil, _ body: () async throws -> T
    ) async throws -> T {
        let log = self.log
        let spawns = self.spawns
        let record: @Sendable (HostGitPreparedCommand) -> Void = { spawns.add($0) }
        return try await HostGitNotices.$testCapture.withValue(log) {
            try await HostGitConfinementSwitch.$testOverride.withValue(on) {
                try await HostGitConfinementAdapter.$testState.withValue(state) {
                    try await HostGitConfinementAdapter.$testHelperPath.withValue(helper) {
                        try await GitRunner.HostGitTestHooks.$confinementStatus.withValue(forced) {
                            try await GitRunner.HostGitTestHooks.$spawnedCommand.withValue(record) {
                                try await body()
                            }
                        }
                    }
                }
            }
        }
    }
}

@Suite("host-git confinement: the runner", .serialized, .hostGitTestTrust)
struct HostGitConfinementRunnerTests {
    init() {
        TestProcessGuards.install()
    }

    private func dataFolderHasNoConfineFolder() -> Bool {
        !FileManager.default.fileExists(atPath: NucleicPaths.dataRoot.path + "/host-git/confine")
    }

    // MARK: switch off, and the call through the helper

    /// SB1-1 and the switch-off parity: a status call inside a root (class L) is spawned through the helper with the
    /// switch on (the helper, version 1, class `L`, 43 values, `--`, git, the same arguments), with the confined result
    /// equal to the unconfined one and no output on standard error (F0-2); with the switch off the same call is spawned
    /// exactly as the runner prepared it: git itself, the same arguments, the same environment but for `TMPDIR`, no
    /// `confine` folder, no self-test. Fails with `wrap` returning its input (the first expectation) or with the
    /// switch-off path wrapping (the parity ones).
    @Test(.timeLimit(.minutes(3))) func aCallInsideARootIsSpawnedThroughTheHelper() async throws {
        let repo = try await GitTestRepo(controlled: true)
        let helper = try builtHelperPath()
        let unstarted = HostGitConfinementState(settings: HostGitConfinementState.Settings())

        // Switch off first (a started state would create folders): the call as it always was.
        let offLog = SpawnLog()
        let off = try await HostGitConfinementSwitch.$testOverride.withValue(false) {
            try await HostGitConfinementAdapter.$testState.withValue(unstarted) {
                try await GitRunner.HostGitTestHooks.$spawnedCommand.withValue({ offLog.add($0) }) {
                    try await repo.git.run(["status", "--porcelain"], in: repo.root)
                }
            }
        }
        #expect(off.status == 0)
        #expect(dataFolderHasNoConfineFolder(), "the switch is off but a folder was made")
        #expect(await unstarted.status() == .pending)
        #expect(await unstarted.selfTestCount == 0)
        let offCommand = try #require(offLog.commands(verb: "status").first)
        #expect(!offCommand.executablePath.hasSuffix(HostGitConfinementAdapter.helperName))
        #expect(offCommand.arguments.first != "1", "the switch is off but the call is wrapped")

        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
        let on = try await confined.scope { try await repo.git.run(["status", "--porcelain"], in: repo.root) }
        #expect(on.status == off.status)
        #expect(on.stdout == off.stdout)
        #expect(on.stderr.isEmpty, "stderr under confinement: \(on.stderr)")
        let onCommand = try #require(confined.spawns.commands(verb: "status").first)
        #expect(onCommand.executablePath == helper)
        #expect(onCommand.arguments[0] == "1" && onCommand.arguments[1].hasPrefix("L"), "protocol 1, class L")
        #expect(onCommand.arguments.count == offCommand.arguments.count + HostGitConfinementAdapter.helperPrefixCount)
        #expect(SpawnLog.gitArguments(onCommand) == offCommand.arguments, "the confined call's own arguments changed")
        // git's messages in English for the classifier (`LC_MESSAGES=C`), nothing of the locale beyond them, no `DYLD_*`.
        #expect(onCommand.environment["LC_MESSAGES"] == "C" && onCommand.environment["LC_ALL"] == nil
                && onCommand.environment["LANGUAGE"] == nil && !onCommand.environment.keys.contains { $0.hasPrefix("DYLD_") })
        let confinedOnly: Set<String> = [
            "TMPDIR", "LC_MESSAGES", "LANGUAGE", "LC_ALL", "LC_CTYPE", "LC_COLLATE", "LC_NUMERIC", "LC_MONETARY", "LC_TIME",
        ]
        var onEnvironment = onCommand.environment
        let tmpdir = try #require(onEnvironment["TMPDIR"])
        for key in confinedOnly { onEnvironment.removeValue(forKey: key) }
        var offEnvironment = offCommand.environment
        for key in confinedOnly { offEnvironment.removeValue(forKey: key) }
        offEnvironment = offEnvironment.filter { !$0.key.hasPrefix("DYLD_") }
        #expect(onEnvironment == offEnvironment, "the environment changed beyond TMPDIR")
        #expect(tmpdir.contains("/host-git/confine/") && tmpdir.hasSuffix("/tmp"), "TMPDIR is the area's tmp: \(tmpdir)")
    }

    /// Join round, point (b): an `init` and a `clone` inside a root run through the real helper as classes S and C, each
    /// with an area leased by the STAGE of the call (the supervisor's ruling after review r1: the module checks the area's
    /// key against the stage's; before it the app leased by the folder above the would-be repository, and the module then
    /// refused with `.scratchUnavailable`). The repository is made and usable, the area of the call is gone afterwards (a
    /// stage's area and key folder are removed at release), and the call kind is the one the adapter names. Fails with the
    /// old lease key (the call is refused: M117) or with the area left behind.
    @Test(.timeLimit(.minutes(5))) func aSetUpInsideARootIsConfinedWithTheAreaOfItsStage() async throws {
        let helper = try builtHelperPath()
        let source = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
        let fresh = source.container + "/fresh-init"
        try FileManager.default.createDirectory(atPath: fresh, withIntermediateDirectories: true)

        let made = try await confined.scope { try await source.git.run(["init", "-b", "main"], in: fresh) }
        #expect(made.status == 0, "init under confinement: \(made.stderr)")
        #expect(FileManager.default.fileExists(atPath: fresh + "/.git/HEAD"), "no repository was made")
        let initCall = try #require(confined.spawns.commands(verb: "init").first)
        #expect(initCall.executablePath == helper)
        #expect(initCall.arguments[1].hasPrefix("S"), "class S: \(initCall.arguments[1])")
        #expect(initCall.arguments.count > HostGitConfinementAdapter.helperPrefixCount)

        let destination = source.container + "/cloned"
        let cloned = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await confined.scope {
                try await source.git.run(["clone", source.root, destination], in: source.container)
            }
        }
        #expect(cloned.status == 0, "clone under confinement: \(cloned.stderr)")
        #expect(FileManager.default.fileExists(atPath: destination + "/README.md"), "the clone has no work tree")
        let cloneCall = try #require(confined.spawns.commands(verb: "clone").first)
        #expect(cloneCall.executablePath == helper)
        #expect(cloneCall.arguments[1].hasPrefix("C"), "class C: \(cloneCall.arguments[1])")

        // The stages' areas went back at the end of each call: no key folder of a stage and no area is left.
        let confineFolder = NucleicPaths.dataRoot.path + "/host-git/confine"
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: confineFolder)) ?? [])
            .filter { !$0.hasSuffix(".live") && $0 != "selftest" }
        for key in left {
            let inside = ((try? FileManager.default.contentsOfDirectory(atPath: confineFolder + "/" + key)) ?? [])
                .filter { !$0.hasSuffix(".lock") }
            #expect(inside.isEmpty, "an area of a call was left behind in \(key): \(inside)")
        }
    }

    /// The switch off, over every call shape: the spawn handed to the child is the prepared command itself (the hook's
    /// arguments equal the long-standing `spawnedArguments` hook's), git is the program, nothing of the confinement is
    /// created, and no state is touched. Covers `run`, `runBytes`, `runRedirected`, `runStreamingInput`, `runSpliced` and
    /// `runPathspecFile`. Fails with any of them wrapping while the switch is off.
    @Test(.timeLimit(.minutes(3))) func theSwitchOffLeavesEveryCallByteIdentical() async throws {
        let repo = try await GitTestRepo(controlled: true)
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        let unstarted = HostGitConfinementState(settings: HostGitConfinementState.Settings())
        let seen = SpawnLog()
        let argumentsSeen = LockedList()
        try await HostGitConfinementSwitch.$testOverride.withValue(false) {
            try await HostGitConfinementAdapter.$testState.withValue(unstarted) {
                try await GitRunner.HostGitTestHooks.$spawnedCommand.withValue({ seen.add($0) }) {
                    try await GitRunner.HostGitTestHooks.$spawnedArguments.withValue({ argumentsSeen.add($0) }) {
                        _ = try await repo.git.run(["status", "--porcelain"], in: repo.root)
                        _ = try await repo.git.runBytes(["diff", "--name-only"], in: repo.root)
                        _ = try await repo.git.runRedirected(["rev-parse", "HEAD"], in: repo.root)
                        _ = try await repo.git.runStreamingInput(["hash-object", "--stdin"], in: repo.root) { sink in
                            try await sink.write(Data("x\n".utf8))
                        }
                        _ = try await repo.git.runSpliced(["ls-files", "-z", "--"], ["a.txt", "b.txt"], in: repo.root)
                        _ = try await repo.git.runPathspecFile(["add", "-N"], paths: ["a.txt"], in: repo.root)
                    }
                }
            }
        }
        let commands = seen.commands
        #expect(commands.count == argumentsSeen.all.count, "every spawn reached both hooks")
        func key(_ arguments: [String]) -> String { arguments.joined(separator: "\u{1}") }
        #expect(
            commands.map { key($0.arguments) }.sorted() == argumentsSeen.all.map(key).sorted(),
            "the spawn handed to the child is the prepared command")
        for command in commands {
            #expect(!command.executablePath.hasSuffix(HostGitConfinementAdapter.helperName))
        }
        let pathspec = try #require(seen.commands(verb: "add").first)
        let fileArgument = try #require(pathspec.arguments.first { $0.hasPrefix("--pathspec-from-file=") })
        #expect(fileArgument.contains(NSTemporaryDirectory()) || fileArgument.contains("/nucleic-pathspec-"),
                "the switch is off: the pathspec file stays under the temporary folder: \(fileArgument)")
        #expect(!fileArgument.contains("/host-git/confine/"))
        #expect(dataFolderHasNoConfineFolder())
        #expect(await unstarted.status() == .pending)
        #expect(await unstarted.selfTestCount == 0)
        #expect(await unstarted.compileCount == 0)
    }

    // MARK: unavailable

    /// SB1-4, B-3: a call that writes in a project that cannot be protected is refused with M117 before git starts (no
    /// spawn of that verb, nothing changed), never run unprotected and never retried; the notice is posted once for the
    /// repository. Fails with the unavailable branch falling through (the branch is made).
    @Test(.timeLimit(.minutes(3))) func aWriteIsRefusedWhenTheProjectIsUnavailable() async throws {
        let repo = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: "/nonexistent/helper", selfTestsWithIt: false)
        var thrown: HostGitRefusal?
        do {
            _ = try await confined.scope(forced: .unavailable(.selfTestFailed)) {
                try await repo.git.run(["branch", "never-made"], in: repo.root)
            }
        } catch let refusal as HostGitRefusal {
            thrown = refusal
        }
        guard case .confinementUnavailable(let reason, let hash)? = thrown else {
            Issue.record("expected the M117 refusal, got \(String(describing: thrown))")
            return
        }
        #expect(reason == .selfTestFailed)
        #expect(hash.count == 8)
        #expect(confined.spawns.commands(verb: "branch").isEmpty, "git was started for a refused write")
        let branches = try PlainGit.run(["branch", "--list", "never-made"], in: repo.root)
        #expect(branches.isEmpty, "the refused branch was made: \(branches)")
        let notices = confined.log.notices.filter { $0.kind == .confinementUnavailable }
        #expect(notices.count == 1 && notices.first?.detail == "self-test-failed" && notices.first?.verb == "branch")
        // The second write in the same repository: refused again, no second banner (once per repository and run).
        do {
            _ = try await confined.scope(forced: .unavailable(.selfTestFailed)) {
                try await repo.git.run(["branch", "never-made-either"], in: repo.root)
            }
            Issue.record("the second write ran")
        } catch is HostGitRefusal {}
        #expect(confined.log.notices.filter { $0.kind == .confinementUnavailable }.count == 1, "one banner per repository and run")
    }

    /// SB1-5: a READ in the same unavailable project runs as it does with the switch off (not confined, not refused), with
    /// one log line. Fails with the branch throwing for reads too.
    @Test(.timeLimit(.minutes(3))) func aReadStillRunsWhenTheProjectIsUnavailable() async throws {
        let repo = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: "/nonexistent/helper", selfTestsWithIt: false)
        let result = try await confined.scope(forced: .unavailable(.caseSensitiveVolume)) {
            try await repo.git.run(["status", "--porcelain"], in: repo.root)
        }
        #expect(result.status == 0)
        let command = try #require(confined.spawns.commands(verb: "status").first)
        #expect(!command.executablePath.hasSuffix(HostGitConfinementAdapter.helperName))
        #expect(confined.log.lines.contains { $0.line.hasPrefix("hostgit.confine.unavailable") && $0.line.contains("reason=case-sensitive") })
        #expect(confined.log.notices.allSatisfy { $0.kind != .confinementUnavailable }, "a read raised the banner")
    }

    /// A call outside every policy root (an exempt project) is not governed: no area, no wait for the self-test, run as
    /// before even with the switch on and an unavailable state. Fails with `governed` true for it.
    @Test(.timeLimit(.minutes(3))) func aCallOutsideThePredicateIsNotConfined() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let root = try scratch.folder("plain")
        _ = try PlainGit.run(["init", "-b", "main", root], in: scratch.path)
        let confined = try await Confined.make(helper: "/nonexistent/helper", selfTestsWithIt: false)
        let result = try await confined.scope(forced: .unavailable(.selfTestFailed)) {
            try await GitRunner().run(["branch", "fine"], in: root)
        }
        #expect(result.status == 0 || result.status == 128)
        #expect(confined.log.notices.allSatisfy { $0.kind != .confinementUnavailable })
        #expect(dataFolderHasNoConfineFolder())
    }

    // MARK: the wiring, with the stand-in helper

    /// SB1-13 and SB1-14, and the release on every path (Q-M1): a confined call's `TMPDIR` is its area's `tmp`, the
    /// helper gets descriptors 3 (and not 4 without a compiled profile), and the area is emptied and leasable again after
    /// the call: on success, when the call fails, on a time-out and on cancellation. Each path's area held the stand-in's
    /// junk file while the call ran. Fails with `wrap` not setting `TMPDIR` (the tmpdir expectation) or the cleanup not
    /// releasing the area (the junk file survives, the area stays busy).
    @Test(.timeLimit(.minutes(3))) func theAreaIsReleasedAndEmptiedOnEveryPath() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let helper = try scratch.standInHelper()
        let repo = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: false)

        func areaTmp() throws -> String {
            try #require(scratch.read("marks/tmpdir")).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func expectReleased(_ path: String, _ label: String) throws {
            #expect(!FileManager.default.fileExists(atPath: path + "/junk"), "\(label): the area was not emptied")
            let again = confined.state.leaseArea(repository: repo.root + "/.git")
            defer { again?.release() }
            #expect(again.map { $0.path + "/tmp" } == path, "\(label): the area is not leasable again (\(String(describing: again?.path)))")
        }

        // Success: the call runs git through the stand-in; TMPDIR is the area's tmp; descriptor 3 only.
        let ok = try await confined.scope(forced: .available) { try await repo.git.run(["status", "--porcelain"], in: repo.root) }
        #expect(ok.status == 0)
        let tmp = try areaTmp()
        #expect(tmp.contains("/host-git/confine/") && tmp.hasSuffix("/tmp"))
        let descriptors = scratch.read("marks/fds") ?? ""
        // Descriptor 3 is the status pipe; with no compiled profile the module puts /dev/null on 4 (the helper then compiles itself).
        #expect(descriptors.split(separator: " ").contains("3"), "fds: \(descriptors)")
        try expectReleased(tmp, "success")

        // Failure: the helper reports byte 71 (it could not start git): M117, nothing retried, the area back.
        try scratch.setMode("fail71")
        let before = confined.spawns.commands(verb: "status").count
        var failure: HostGitRefusal?
        do {
            _ = try await confined.scope(forced: .available) { try await repo.git.run(["status", "--porcelain"], in: repo.root) }
        } catch let refusal as HostGitRefusal {
            failure = refusal
        }
        guard case .confinementUnavailable(.helperRefused, _)? = failure else {
            Issue.record("a helper failure must be M117 (helper refused), got \(String(describing: failure))")
            return
        }
        #expect(confined.spawns.commands.filter { $0.executablePath == helper }.count >= before + 1)
        try expectReleased(try areaTmp(), "helper failure")

        // Time-out: the stand-in sleeps; the call is killed at its bound.
        try scratch.setMode("sleep")
        do {
            _ = try await confined.scope(forced: .available) {
                try await repo.git.run(["status", "--porcelain"], in: repo.root, timeout: 1)
            }
            Issue.record("the sleeping call returned")
        } catch is GitError {}
        try expectReleased(try areaTmp(), "time-out")

        // Cancellation: the task is cancelled while the stand-in sleeps.
        try? FileManager.default.removeItem(atPath: scratch.path + "/marks/started")
        let task = Task {
            try await confined.scope(forced: .available) { try await repo.git.run(["status", "--porcelain"], in: repo.root) }
        }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: scratch.path + "/marks/started") {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        task.cancel()
        _ = await task.result
        try expectReleased(try areaTmp(), "cancellation")
        #expect(confined.log.notices.contains { $0.kind == .confinementUnavailable && $0.detail == "helper-refused" })
    }

    /// SB1-15: a helper that fails is never retried unconfined: exactly one spawn of the call (the helper), git itself is
    /// never started for it, the refusal is M117 and the repository was not changed. Fails with the after-call ignoring
    /// the status byte (the call then returns git's "no output" as a result).
    @Test(.timeLimit(.minutes(3))) func aHelperFailureIsNeverRetriedUnconfined() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let helper = try scratch.standInHelper()
        try scratch.setMode("fail71")
        let repo = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: false)
        do {
            _ = try await confined.scope(forced: .available) { try await repo.git.run(["branch", "retry-me"], in: repo.root) }
            Issue.record("the failed helper's call returned a result")
        } catch let refusal as HostGitRefusal {
            guard case .confinementUnavailable(.helperRefused, _) = refusal else {
                Issue.record("expected M117 (helper refused): \(refusal)")
                return
            }
        }
        let branchCalls = confined.spawns.commands.filter { $0.arguments.contains("retry-me") }
        #expect(branchCalls.count == 1, "the call was spawned \(branchCalls.count) times")
        #expect(branchCalls.first?.executablePath == helper)
        #expect(try PlainGit.run(["branch", "--list", "retry-me"], in: repo.root).isEmpty)
    }

    /// R-3: `runPathspecFile`, confined, reads its NUL-separated file from the leased area's `args` folder (written with
    /// exclusive create), the argument names that copy, and `add -N` does what it does unconfined. With the switch on and
    /// the call not confined the temporary file serves as before (the unavailable-read case runs `status`, not this). Fails
    /// with `confineCall` leaving the argument at the temporary file (the area expectation).
    @Test(.timeLimit(.minutes(3))) func aConfinedPathspecFileIsWrittenIntoTheArea() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let helper = try scratch.standInHelper()
        let repo = try await GitTestRepo(controlled: true)
        try repo.write("new file.txt", "x\n")
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: false)
        let result = try await confined.scope(forced: .available) {
            try await repo.git.runPathspecFile(["add", "-N"], paths: ["new file.txt"], in: repo.root)
        }
        #expect(result.status == 0, "stderr: \(result.stderr)")
        let command = try #require(confined.spawns.commands(verb: "add").first)
        let argument = try #require(SpawnLog.gitArguments(command).first { $0.hasPrefix("--pathspec-from-file=") })
        #expect(argument.contains("/host-git/confine/") && argument.contains("/args/pathspec-"), "\(argument)")
        #expect(!argument.contains("nucleic-pathspec-"), "still the temporary file: \(argument)")
        let listing = try PlainGit.run(["ls-files", "--error-unmatch", "--", "new file.txt"], in: repo.root)
        #expect(listing.contains("new file.txt"), "git did not read the pathspec file")
        // Released: the copy is gone with the area's emptying.
        let path = String(argument.dropFirst("--pathspec-from-file=".count))
        #expect(!FileManager.default.fileExists(atPath: path), "the area's copy survived the call")
    }

    // MARK: through the built helper

    /// F0-2, item 129: status, diff and commit give the same results confined and not, with empty standard error. Fails
    /// with a call under the helper failing on a read git needs (GITPREFIX, PROFILE, WORKDIR missing).
    @Test(.timeLimit(.minutes(5))) func aConfinedStatusDiffAndCommitGiveTheUnconfinedResult() async throws {
        let helper = try builtHelperPath()
        let repo = try await GitTestRepo(controlled: true)
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
        try repo.write("tracked.txt", "one\n")
        try repo.write("README.md", "# changed\n")
        let status = try await confined.scope { try await repo.git.run(["status", "--porcelain"], in: repo.root) }
        let diff = try await confined.scope { try await repo.git.run(["diff", "--numstat"], in: repo.root) }
        let addAll = try await confined.scope { try await repo.git.run(["add", "-A"], in: repo.root) }
        let commit = try await confined.scope {
            try await repo.git.run(["commit", "-m", "confined commit"], in: repo.root)
        }
        for result in [status, diff, addAll, commit] { #expect(result.stderr.isEmpty, "stderr: \(result.stderr)") }
        #expect(status.status == 0 && status.stdout.contains("tracked.txt") && status.stdout.contains("README.md"))
        #expect(diff.stdout.contains("README.md"))
        #expect(addAll.status == 0)
        #expect(commit.status == 0, "commit: \(commit.stderr)")
        let head = try PlainGit.run(["log", "-1", "--format=%s"], in: repo.root)
        #expect(head.trimmingCharacters(in: .whitespacesAndNewlines) == "confined commit")
        #expect(confined.spawns.commands(verb: "commit").allSatisfy { $0.executablePath == helper })
    }

    /// SB1-8: the user's own global excludes file (outside every root, in a folder the profiles deny to read) still
    /// applies under confinement: `add -A` leaves `.env` unstaged, as it does unconfined (control first). Fails with
    /// `readFiles` without the user's files (the confined git cannot read the excludes and stages `.env`).
    @Test(.timeLimit(.minutes(5))) func theUsersGlobalExcludesStillApplyUnderConfinement() async throws {
        let helper = try builtHelperPath()
        let scratch = try Scratch()
        defer { scratch.remove() }
        // The user's excludes are git's default file (`$HOME/.config/git/ignore`, the XDG default of R8): the profile names
        // it in `S/global`, and the confined git must still read it. HOME is bound for the whole test, repositories'
        // creation included: a profile is built (and kept) on a repository's first call.
        let home = try scratch.folder("home")
        _ = try scratch.folder("home/.config/git")
        try ".env\n".write(toFile: home + "/.config/git/ignore", atomically: true, encoding: .utf8)
        let globalConfig = home + "/gitconfig"
        try "[user]\n\tname = T\n\temail = t@nucleic.invalid\n".write(toFile: globalConfig, atomically: true, encoding: .utf8)

        try await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home]) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(globalConfig) {
                func staged(_ repo: GitTestRepo, on: Bool, confined: Confined) async throws -> [String] {
                    try repo.write(".env", "SECRET=1\n")
                    try repo.write("keep.txt", "k\n")
                    _ = try await confined.scope(on: on) { try await repo.git.run(["add", "-A"], in: repo.root) }
                    return try PlainGit.run(["diff", "--cached", "--name-only"], in: repo.root)
                        .split(separator: "\n").map(String.init).sorted()
                }
                let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
                let controlRepo = try await GitTestRepo(controlled: true)
                let repo = try await GitTestRepo(controlled: true)
                let control = try await staged(controlRepo, on: false, confined: confined)
                #expect(control == ["keep.txt"], "control: the excludes did not apply unconfined: \(control)")
                let under = try await staged(repo, on: true, confined: confined)
                #expect(under == ["keep.txt"], "under confinement the user's excludes were lost: \(under)")
            }
        }
    }

    /// SB1-10, M118: a link planted after the last check, at the repository's own reflog, is refused at the operating
    /// system. The outside sentinel is unchanged (bytes), the call throws M118 (`confinedWriteStoppedOutside`), the
    /// repository is quarantined (a later call is refused) and the banner is posted. The control (switch off, same plant,
    /// another repository) must write the sentinel. Fails with classify's inside branch answering `.refusedElsewhere`
    /// (the call would return git's failure as a plain result) or with the control not writing.
    @Test(.timeLimit(.minutes(5))) func aLinkPlantedAfterTheLastCheckIsRefusedAtTheReflog() async throws {
        let helper = try builtHelperPath()
        let scratch = try Scratch()
        defer { scratch.remove() }
        let outside = try scratch.folder("outside")
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
        let controlRepo = try await GitTestRepo(controlled: true)
        let confinedRepo = try await GitTestRepo(controlled: true)

        func attempt(on: Bool, sentinelName: String, repo: GitTestRepo) async throws -> (sentinel: Data, thrown: HostGitRefusal?, repo: GitTestRepo) {
            let sentinel = outside + "/" + sentinelName
            try Data("sentinel\n".utf8).write(to: URL(fileURLWithPath: sentinel))
            let reflog = repo.root + "/.git/logs/HEAD"
            let planted = PlantOnce()
            var thrown: HostGitRefusal?
            do {
                _ = try await confined.scope(on: on) {
                    try await GitRunner.HostGitTestHooks.$afterLastCheck.withValue({ verb in
                        guard verb == "commit", planted.claim() else { return }
                        try? FileManager.default.removeItem(atPath: reflog)
                        symlink(sentinel, reflog)
                    }) {
                        try await repo.git.run(["commit", "--allow-empty", "-m", "planted"], in: repo.root)
                    }
                }
            } catch let refusal as HostGitRefusal {
                thrown = refusal
            }
            return (try Data(contentsOf: URL(fileURLWithPath: sentinel)), thrown, repo)
        }

        let control = try await attempt(on: false, sentinelName: "control", repo: controlRepo)
        #expect(
            control.sentinel.count > "sentinel\n".utf8.count,
            "control did not write: the fact is not as measured (the sentinel is \(control.sentinel.count) bytes)")

        let confinedRun = try await attempt(on: true, sentinelName: "confined", repo: confinedRepo)
        #expect(confinedRun.sentinel == Data("sentinel\n".utf8), "the confined call wrote through the link")
        guard case .confinedWriteStoppedOutside(let hash, _)? = confinedRun.thrown else {
            Issue.record("expected M118, got \(String(describing: confinedRun.thrown))")
            return
        }
        #expect(hash.count == 8)
        #expect(confined.log.notices.contains { $0.kind == .confinedRefusal })
        #expect(confined.log.lines.contains { $0.line.hasPrefix("hostgit.quarantine") && $0.line.contains("cause=confined-refusal") })
        // Quarantined: the repository is in the quarantine set, and the next call in it is refused before anything runs (by
        // the quarantine, or by the resolver's own refusal of the planted link, whichever comes first).
        let common = confinedRun.repo.root + "/.git"
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: common), commonDirectory: common))
        do {
            _ = try await confined.scope { try await confinedRun.repo.git.run(["status"], in: confinedRun.repo.root) }
            Issue.record("a call ran in a quarantined repository")
        } catch is HostGitRefusal {}
    }

    /// SB1-18, class G: a commit signed with an ssh key in a folder the profiles deny to read (a throwaway key made in this
    /// test's scratch folder, never a real one) is made under confinement: the signing class lets the signer read the key's
    /// folder (`signingReads`) and writes its buffer under the call's own fresh folder. The control (switch off) must sign
    /// first. Fails with `signingReads` empty (the signer cannot read the key: the commit fails or is unsigned) or with the
    /// class not `G`.
    @Test(.timeLimit(.minutes(5))) func aSignedCommitWithAKeyInADeniedFolderUnderTheSigningClass() async throws {
        let helper = try builtHelperPath()
        let scratch = try Scratch()
        defer { scratch.remove() }
        let keys = try scratch.folder("keys")
        let make = Process()
        make.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        make.arguments = ["-q", "-t", "ed25519", "-N", "", "-C", "throwaway", "-f", keys + "/signing-key"]
        make.standardOutput = FileHandle.nullDevice
        make.standardError = FileHandle.nullDevice
        try make.run()
        make.waitUntilExit()
        try #require(make.terminationStatus == 0, "the throwaway key was not made")
        let home = try scratch.folder("home")
        let globalConfig = home + "/gitconfig"
        try """
            [user]
            \tname = T
            \temail = t@nucleic.invalid
            \tsigningkey = \(keys)/signing-key
            [gpg]
            \tformat = ssh
            [commit]
            \tgpgsign = true

            """.write(toFile: globalConfig, atomically: true, encoding: .utf8)

        try await HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": home]) {
            try await GitRunner.HostGitTestHooks.$userGlobalConfig.withValue(globalConfig) {
                let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
                let controlRepo = try await GitTestRepo(controlled: true)
                let repo = try await GitTestRepo(controlled: true)
                func signed(_ repo: GitTestRepo, on: Bool) async throws -> (status: Int32, stderr: String, header: String) {
                    let result = try await confined.scope(on: on) {
                        try await repo.git.run(["commit", "--allow-empty", "-m", "signed"], in: repo.root)
                    }
                    return (result.status, result.stderr, try PlainGit.run(["cat-file", "commit", "HEAD"], in: repo.root))
                }
                let control = try await signed(controlRepo, on: false)
                #expect(
                    control.status == 0 && control.header.contains("gpgsig"),
                    "control did not sign: the fact is not as measured (status \(control.status): \(control.stderr))")
                let under = try await signed(repo, on: true)
                #expect(under.status == 0, "the signed commit failed under confinement: \(under.stderr)")
                #expect(under.header.contains("gpgsig"), "the commit under confinement is not signed")
                let commit = confined.spawns.commands(verb: "commit").last
                #expect(commit?.executablePath == helper)
                #expect(commit?.arguments.dropFirst().first?.hasPrefix("G") == true, "the signing class: \(commit?.arguments.prefix(2) ?? [])")
            }
        }
    }

    /// SB1-11: `branch -D` under confinement is not a failure: git may print its "could not lock config" line (a branch's
    /// settings live in the repository's own config, which the protection keeps read-only for the private copy), but it
    /// exits 0, the branch is gone, and nothing is thrown. Fails with the config-lock pattern dropped from `classify`
    /// (the call would throw M118 or fail).
    @Test(.timeLimit(.minutes(5))) func aBranchDeleteIsNotAFailureUnderConfinement() async throws {
        let helper = try builtHelperPath()
        let repo = try await GitTestRepo(controlled: true)
        try PlainGit.runChecked(["branch", "topic"], in: repo.root)
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)
        let result = try await confined.scope { try await repo.git.run(["branch", "-D", "topic"], in: repo.root) }
        #expect(result.status == 0, "branch -D: \(result.stderr)")
        #expect(try PlainGit.run(["branch", "--list", "topic"], in: repo.root).isEmpty)
        #expect(confined.log.notices.allSatisfy { $0.kind != .confinedRefusal && $0.kind != .confinementUnavailable })
    }

    /// MEASUREMENT AND SOUNDNESS (join round): a sequence of 60 git calls of mixed classes on a throwaway repository, once
    /// unconfined (switch off) and once confined (switch on, the real helper), in two repositories made alike: 8 rounds of
    /// write file, `status` (L, read), `add -A` (L), `commit` (L), `log` (read), `branch` (L), `diff --stat` (read), `push`
    /// to a local bare repository (N), then 2 `init` (S) and 2 `clone` (C): 8 x 7 + 4 = 60 calls. Asserted: every call has
    /// the same exit status confined and unconfined, both repositories end with the same commits, branches and bare
    /// refs, and no call was refused or quarantined. PRINTED (not asserted: a loaded Mac): total and mean time per call
    /// with the switch off and on, and the mean per class (`helper-seq ...`).
    @Test(.timeLimit(.minutes(20))) func aSequenceOfSixtyMixedCallsIsEqualConfinedAndUnconfinedAndTimed() async throws {
        let helper = try builtHelperPath()
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)

        struct Outcome { var statuses: [Int32] = []; var millis: [String: [Double]] = [:] }
        func sequence(on: Bool) async throws -> (Outcome, GitTestRepo, String) {
            let repo = try await GitTestRepo(controlled: true)
            let bare = repo.container + "/remote.git"
            try PlainGit.runChecked(["init", "--bare", "-b", "main", bare], in: repo.container)
            var outcome = Outcome()
            func call(_ label: String, _ arguments: [String], in folder: String) async throws {
                let started = ContinuousClock.now
                let result = try await confined.scope(on: on) { try await repo.git.run(arguments, in: folder) }
                let elapsed = ContinuousClock.now - started
                outcome.statuses.append(result.status)
                outcome.millis[label, default: []].append(
                    Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
            }
            for round in 0..<8 {
                try repo.write("seq-\(round).txt", "round \(round)\n")
                try await call("L-read", ["status", "--porcelain"], in: repo.root)
                try await call("L-write", ["add", "-A"], in: repo.root)
                try await call("L-write", ["commit", "-m", "round \(round)"], in: repo.root)
                try await call("L-read", ["log", "--oneline", "-n", "3"], in: repo.root)
                try await call("L-write", ["branch", "b\(round)"], in: repo.root)
                try await call("L-read", ["diff", "HEAD~1", "--stat"], in: repo.root)
                try await call("N", ["push", "--end-of-options", "file://" + bare, "HEAD:refs/heads/main"], in: repo.root)
            }
            for index in 0..<2 {
                let folder = repo.container + "/seq-init-\(index)"
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
                try await call("S", ["init", "-b", "main"], in: folder)
            }
            for index in 0..<2 {
                try await call("C", ["clone", bare, repo.container + "/seq-clone-\(index)"], in: repo.container)
            }
            return (outcome, repo, bare)
        }

        let (off, offRepo, offBare) = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await sequence(on: false)
        }
        let (on, onRepo, onBare) = try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await sequence(on: true)
        }
        #expect(off.statuses.count == 60 && on.statuses.count == 60)
        #expect(on.statuses == off.statuses, "the exit statuses differ: confined \(on.statuses) unconfined \(off.statuses)")
        #expect(off.statuses.allSatisfy { $0 == 0 }, "an unconfined call failed: \(off.statuses)")
        func state(_ repo: GitTestRepo, _ bare: String) throws -> [String] {
            // The subjects sorted: commits made in the same second come out of `log` in either order.
            [try PlainGit.run(["log", "--format=%s", "--all"], in: repo.root).split(separator: "\n").sorted().joined(separator: "\n"),
             try PlainGit.run(["branch", "--format=%(refname:short)"], in: repo.root),
             try PlainGit.run(["for-each-ref", "--format=%(refname)"], in: bare)]
        }
        let onState = try state(onRepo, onBare)
        let offState = try state(offRepo, offBare)
        #expect(onState == offState, "the two repositories ended differently: confined \(onState) unconfined \(offState)")
        #expect(confined.log.notices.allSatisfy { $0.kind != .confinedRefusal && $0.kind != .confinementUnavailable })
        func mean(_ values: [Double]?) -> Double { (values ?? []).isEmpty ? 0 : values!.reduce(0, +) / Double(values!.count) }
        let total: (Outcome) -> Double = { $0.millis.values.flatMap { $0 }.reduce(0, +) }
        let line = ["L-read", "L-write", "N", "S", "C"].map { label in
            "\(label) off=\(Int(mean(off.millis[label]))) on=\(Int(mean(on.millis[label])))"
        }.joined(separator: " | ")
        print("helper-seq calls=60 off-total-ms=\(Int(total(off))) on-total-ms=\(Int(total(on))) "
              + "off-mean-ms=\(Int(total(off) / 60)) on-mean-ms=\(Int(total(on) / 60)) "
              + "extra-per-call-ms=\(Int((total(on) - total(off)) / 60)) | \(line)")
    }

    /// MEASUREMENT (freeze (g) 1; not an assertion on time): how many git processes one chat turn's end costs and what the
    /// confinement adds per call. A turn's end is `status(of:)` (the turn-end reads) and the commit (`finalize`), run with the
    /// switch off and then on in the same repository. The counts are asserted (a confined call count must equal the
    /// unconfined one: nothing is retried and nothing is added); the times are printed (`SB1-A-MEASURE`) for the report.
    @Test(.timeLimit(.minutes(5))) func aTurnEndsGitCallsAreCountedAndTimed() async throws {
        let helper = try builtHelperPath()
        let repo = try await GitTestRepo(controlled: true)
        let manager = GitWorktreeManager(now: { Date(timeIntervalSince1970: 1_700_000_000) })
        let project = repo.project()
        let worktree = try await manager.create(for: SessionID(rawValue: "s1"), in: project, base: "main", slug: "alpha")
        let confined = try await Confined.make(helper: helper, selfTestsWithIt: true)

        func turnEnd(on: Bool, file: String) async throws -> (calls: [String], milliseconds: Double) {
            try repo.write(file, "work\n", in: worktree.path)
            let log = SpawnLog()
            let started = ContinuousClock.now
            try await confined.scope(on: on) {
                try await GitRunner.HostGitTestHooks.$spawnedCommand.withValue({ log.add($0) }) {
                    _ = try await manager.status(of: worktree)
                    try await manager.finalize(worktree, commit: .auto(message: "work \(file)"))
                }
            }
            let elapsed = ContinuousClock.now - started
            let verbs = log.commands.compactMap { SpawnLog.verb(of: SpawnLog.gitArguments($0)) }
            return (verbs, Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15)
        }
        // One unmeasured round of each first (profiles built, caches warm), then three measured of each.
        _ = try await turnEnd(on: false, file: "w0.txt")
        _ = try await turnEnd(on: true, file: "w1.txt")
        var off: [(calls: [String], milliseconds: Double)] = []
        var on: [(calls: [String], milliseconds: Double)] = []
        for round in 0..<3 {
            off.append(try await turnEnd(on: false, file: "off\(round).txt"))
            on.append(try await turnEnd(on: true, file: "on\(round).txt"))
        }
        let offCounts = off.map(\.calls.count)
        let onCounts = on.map(\.calls.count)
        // Equal on a quiet Mac. A turn end is 13 calls, or 14 when the user-listing probe (`config`) is refreshed in it, which
        // happens in the switch-off rounds too: on a loaded Mac (the whole-suite run: 14, 14, 13 against 13, 13, 14) a
        // round can fall on either side of that refresh. So: the confinement adds no more than that one probe, and the
        // verbs of a confined round are the verbs of an unconfined one.
        #expect(
            onCounts.max()! <= offCounts.max()! + 1 && onCounts.min()! >= offCounts.min()! - 1,
            "the confinement changed the number of git calls: \(offCounts) against \(onCounts)")
        #expect(
            Set(on.flatMap(\.calls)).isSubset(of: Set(off.flatMap(\.calls)).union(["config"])),
            "a verb the unconfined turn end never runs: \(Set(on.flatMap(\.calls)).subtracting(Set(off.flatMap(\.calls))))")
        func summary(_ runs: [(calls: [String], milliseconds: Double)]) -> String {
            runs.map { "\($0.calls.count) calls \(Int($0.milliseconds)) ms" }.joined(separator: "; ")
        }
        print("SB1-A-MEASURE off: \(summary(off))")
        print("SB1-A-MEASURE on: \(summary(on))")
        print("SB1-A-MEASURE verbs of one turn end: \(off.first?.calls.joined(separator: " ") ?? "")")
    }
}

private final class PlantOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool {
        lock.withLock {
            if done { return false }
            done = true
            return true
        }
    }
}

private final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [[String]] = []
    func add(_ item: [String]) { lock.withLock { items.append(item) } }
    var all: [[String]] { lock.withLock { items } }
}

/// Plain `git` for assertions and fixtures the runner is not the subject of: a controlled environment, no user files.
private enum PlainGit {
    @discardableResult
    static func run(_ arguments: [String], in folder: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", folder] + arguments
        process.environment = [
            "PATH": "/usr/bin:/bin", "HOME": "/var/empty", "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_SYSTEM": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
            "GIT_AUTHOR_NAME": "T", "GIT_AUTHOR_EMAIL": "t@nucleic.invalid",
            "GIT_COMMITTER_NAME": "T", "GIT_COMMITTER_EMAIL": "t@nucleic.invalid",
        ]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    static func runChecked(_ arguments: [String], in folder: String) throws {
        _ = try run(arguments, in: folder)
    }
}
#endif

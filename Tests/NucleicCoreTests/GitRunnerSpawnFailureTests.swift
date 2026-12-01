import Foundation
import Testing

@testable import NucleicCore

/// Regression cover for the descriptor-exhaustion cascade of 2026-10-21 (`DarwinTestEMFILECascade`).
/// With no descriptors left, Darwin's `Pipe()` returned a nil object, the runner assigned it to
/// `Process.standardOutput` (= "inherit"), `launchPOSIX`'s `addStdio` skipped the nil, and git ran
/// with the *runner's* stdout: 734 `rev-parse` SHAs and a 4,215-line `git show` listing landed in
/// the test log while the caller was handed empty output as if it were valid.
///
/// The contract these tests pin: a stdio pipe that can't be created fails the call with a typed
/// error carrying `errno`, **before** the child is launched, and never degrades to inheriting or to
/// /dev/null. Every failure here is injected through ``GitRunner/PipeFactory``.
///
/// A test that really exhausts descriptors (lowering `RLIMIT_NOFILE` with `setrlimit`) was
/// considered and deliberately not written: the limit is process-wide, so in the shared parallel
/// test process it would starve every other suite — the very cascade this guards against.
@Suite("GitRunner pipe-creation failure is loud, typed, and launches nothing")
struct GitRunnerSpawnFailureTests {
    init() { TestProcessGuards.install() }  // round 6f (int-5a item l): the isolated data root and git settings
    /// A factory that succeeds `succeedingFirst` times, then fails with `errno` on every call,
    /// recording how many pipes it was asked for and which it handed out.
    private final class FlakyPipes: @unchecked Sendable {
        private let lock = NSLock()
        private let succeedingFirst: Int
        private let failure: Int32
        private var asked = 0
        private var handedOut: [Pipe] = []

        init(succeedingFirst: Int = 0, errno failure: Int32 = EMFILE) {
            self.succeedingFirst = succeedingFirst
            self.failure = failure
        }

        var factory: GitRunner.PipeFactory {
            GitRunner.PipeFactory { [self] in
                lock.lock()
                defer { lock.unlock() }
                asked += 1
                if asked > succeedingFirst {
                    throw GitRunner.StdioPipeFailure(code: failure)
                }
                let pipe = Pipe()
                handedOut.append(pipe)
                return pipe
            }
        }

        var requests: Int {
            lock.lock()
            defer { lock.unlock() }
            return asked
        }

        var created: [Pipe] {
            lock.lock()
            defer { lock.unlock() }
            return handedOut
        }
    }

    /// A scratch directory whose `marker` file only exists if the spawned shell actually ran —
    /// the "no child was launched" probe.
    private struct LaunchProbe {
        let root: URL
        var marker: URL { root.appendingPathComponent("launched") }
        var script: String { "touch '\(marker.path)'" }
        var launched: Bool { FileManager.default.fileExists(atPath: marker.path) }

        init() throws {
            root = FileManager.default.temporaryDirectory
                .appendingPathComponent("gitrunner-spawnfail-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }

        func cleanup() { try? FileManager.default.removeItem(at: root) }

        func process() -> Process {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/bin/sh")
            process.arguments = ["-c", script]
            process.currentDirectoryURL = root
            return process
        }
    }

    // MARK: spawn

    @Test func spawnThrowsTheTypedErrorAndLaunchesNothing() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        let pipes = FlakyPipes()

        do {
            _ = try await GitRunner.spawn(probe.process(), pipes: pipes.factory)
            Issue.record("a failed pipe creation must throw, not return empty output")
        } catch let failure as GitRunner.StdioPipeFailure {
            #expect(failure == GitRunner.StdioPipeFailure(code: EMFILE))
        } catch {
            Issue.record("expected StdioPipeFailure, got \(error)")
        }

        #expect(pipes.requests == 1, "creation stops at the first failure")
        // Give a wrongly-launched child time to leave its mark before concluding it never ran.
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched, "the child must not be launched without its stdio")
    }

    @Test func aLaterPipeFailingStillLaunchesNothingAndClosesTheEarlierOnes() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        // stdout's pipe is made, stderr's is not: the exact half-built state of the 2026-10-21 run.
        let pipes = FlakyPipes(succeedingFirst: 1)

        await #expect(throws: GitRunner.StdioPipeFailure.self) {
            _ = try await GitRunner.spawn(probe.process(), pipes: pipes.factory)
        }

        #expect(pipes.requests == 2)
        let orphan = try #require(pipes.created.first)
        // The half-built set was closed on the way out, not left holding descriptors.
        #expect(throws: (any Error).self) {
            try orphan.fileHandleForWriting.write(contentsOf: Data([0]))
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched)
    }

    @Test func spawnStillWorksWithTheRealFactory() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }

        let (_, _, child) = try await GitRunner.spawn(probe.process())
        await child.termination.wait()

        #expect(probe.launched)
    }

    @Test func spawnStreamingAndSpawnRedirectedFailTheSameWay() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }

        // Three pipes, the last one missing.
        let streaming = FlakyPipes(succeedingFirst: 2)
        await #expect(throws: GitRunner.StdioPipeFailure.self) {
            _ = try await GitRunner.spawnStreaming(
                probe.process(), pipes: streaming.factory, onExit: {})
        }
        #expect(streaming.requests == 3)

        let redirected = FlakyPipes()
        await #expect(throws: GitRunner.StdioPipeFailure.self) {
            _ = try await GitRunner.spawnRedirected(probe.process(), pipes: redirected.factory)
        }
        #expect(redirected.requests == 1)

        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched)
    }

    // MARK: public entry points

    /// The message a caller sees: which command, and the errno + strerror of the failed pipe.
    private func expectSpawnFailed(
        _ error: any Error, sourceLocation: SourceLocation = #_sourceLocation
    ) {
        guard case GitError.spawnFailed(let message) = error else {
            Issue.record("expected GitError.spawnFailed, got \(error)", sourceLocation: sourceLocation)
            return
        }
        #expect(message.contains("could not create a stdio pipe"), sourceLocation: sourceLocation)
        #expect(message.contains("errno \(EMFILE)"), sourceLocation: sourceLocation)
        #expect(
            message.contains(String(cString: strerror(EMFILE))), sourceLocation: sourceLocation)
    }

    @Test func runSurfacesAnErrnoBearingSpawnFailedNotEmptyOutput() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        var runner = GitRunner(executable: "/bin/sh")
        runner.pipeFactory = FlakyPipes().factory

        do {
            let result = try await runner.run(["-c", probe.script], in: probe.root.path)
            Issue.record("run returned (\(result.status), \(result.stdout.count) bytes) instead of throwing")
        } catch {
            expectSpawnFailed(error)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched)
    }

    @Test func runRedirectedSurfacesAnErrnoBearingSpawnFailed() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        var runner = GitRunner(executable: "/bin/sh")
        runner.pipeFactory = FlakyPipes().factory

        do {
            _ = try await runner.runRedirected(
                ["-c", probe.script], in: probe.root.path,
                stdoutFile: probe.root.appendingPathComponent("out"))
            Issue.record("runRedirected must throw when its stderr pipe can't be created")
        } catch {
            expectSpawnFailed(error)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched)
    }

    @Test func runStreamingInputSurfacesAnErrnoBearingSpawnFailed() async throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        var runner = GitRunner(executable: "/bin/sh")
        runner.pipeFactory = FlakyPipes(succeedingFirst: 1).factory

        do {
            _ = try await runner.runStreamingInput(
                ["-c", probe.script], in: probe.root.path
            ) { _ in
                Issue.record("the producer must not run when the child never started")
            }
            Issue.record("runStreamingInput must throw when a stdio pipe can't be created")
        } catch {
            expectSpawnFailed(error)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(!probe.launched)
    }

    /// `stdoutFile == nil` is the caller asking for stdout to be discarded — a documented API
    /// semantic — and must neither fail nor reach the runner's own stdout.
    @Test func runRedirectedWithoutAStdoutFileDiscardsByRequest() async throws {
        let runner = GitRunner(executable: "/bin/sh")
        let result = try await runner.runRedirected(["-c", "echo discarded"], in: "/tmp")
        #expect(result.status == 0)
        #expect(result.stdout == "")
    }

    // MARK: the real factory and strict addStdio

    @Test func theSystemFactoryYieldsOpenDescriptors() throws {
        let pipe = try GitRunner.PipeFactory.system.make()
        #expect(pipe.fileHandleForReading.fileDescriptor >= 0)
        #expect(pipe.fileHandleForWriting.fileDescriptor >= 0)
        try pipe.fileHandleForReading.close()
        try pipe.fileHandleForWriting.close()
    }

    @Test func theFailureDescriptionNamesErrnoAndStrerror() {
        let text = GitRunner.StdioPipeFailure(code: EMFILE).localizedDescription
        #expect(text.contains("errno \(EMFILE)"))
        #expect(text.contains(String(cString: strerror(EMFILE))))
    }

    #if canImport(Darwin)
    /// A launch whose stdout was never given a stream must fail, not run git on the parent's stdout.
    /// Darwin-only: that is where an assigned-nil `Process.standardOutput` reads back as nil (which
    /// is how the 2026-10-21 nil `Pipe()` reached `addStdio`). A *fresh* Darwin `Process` reports
    /// its inherited stdio handle instead, so the stream is cleared explicitly here.
    /// corelibs-Foundation's getter reports the parent's own stdout handle, so on Linux there is no
    /// "missing" stream to detect there — the pipe factory throwing before launch is the guard on
    /// that platform.
    @Test func launchRefusesAMissingStdioStream() throws {
        let probe = try LaunchProbe()
        defer { probe.cleanup() }
        let process = probe.process()
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardOutput = nil
        try #require(process.standardOutput == nil)

        #expect(throws: (any Error).self) { _ = try GitSpawnedProcess.launch(process) }
        Thread.sleep(forTimeInterval: 0.3)
        #expect(!probe.launched, "a child with an unwired stdout must never start")
    }
    #endif
}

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

    // MARK: public entry points

    // MARK: the real factory and strict addStdio

    #if canImport(Darwin)
    #endif
}

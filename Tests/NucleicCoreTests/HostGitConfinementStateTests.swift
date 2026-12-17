#if os(macOS)
import Darwin
import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety

/// `HostGitConfinementState` against the BUILT helper (`nucleic-git-sandbox`, beside the test bundle in `.build/<config>`):
/// the start-up self-test on this Mac, its failures, the way-b fallback, the bounded wait, the compiled-profile cache,
/// and the fresh folder of a signing call. Each test makes its own state over a temporary data root: the process-wide
/// `shared` instance is never started, and nothing under the real home or data root is touched.
@Suite("HostGitConfinementState (built helper)", .serialized)
struct HostGitConfinementStateTests {
    /// A temporary data root and project, resolved; removed by `remove()`.
    struct Fixture {
        let base: String
        var dataRoot: String { base + "/data" }
        var project: String { base + "/P" }
        var profile: String { base + "/data/host-git/profiles/p" }

        init() throws {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("confine-state-\(UUID().uuidString)")
            for folder in ["data/host-git/profiles/p", "data/host-git/index", "P/.git"] {
                try FileManager.default.createDirectory(
                    at: url.appendingPathComponent(folder), withIntermediateDirectories: true)
            }
            guard let resolved = realpath(url.path, nil) else { throw CocoaError(.fileNoSuchFile) }
            base = String(cString: resolved)
            free(resolved)
        }

        func remove() {
            try? FileManager.default.removeItem(atPath: base)
        }

        func state(helperPath: String?, settings: HostGitConfinementState.Settings = Self.settings())
            async -> HostGitConfinementState
        {
            let state = HostGitConfinementState(settings: settings)
            let project = self.project
            await state.start(
                dataRoot: URL(fileURLWithPath: dataRoot), helperPath: helperPath,
                agentWritableRoots: { [project] })
            return state
        }

        static func settings() -> HostGitConfinementState.Settings {
            var settings = HostGitConfinementState.Settings()
            settings.helperTimeout = .seconds(20)
            settings.selfTestWait = .seconds(60)
            return settings
        }

        func request(_ state: HostGitConfinementState, kind: HostGitConfinementCallKind = .local)
            -> HostGitConfinementRequest
        {
            HostGitConfinementRequest(
                switchOn: true, governed: true, callKind: kind, roots: state.roots(),
                commonDirectory: project + "/.git", gitDirectory: project + "/.git", workTree: project,
                workingDirectory: project, profileFolder: profile, gitExecutable: "/usr/bin/git", gitExecPath: nil,
                programFolders: [], readFiles: [], argumentFiles: [], signingReads: [], knownHostsFiles: [],
                indexCopy: nil, stage: nil, area: state.leaseArea(repository: project + "/.git"))
        }
    }

    /// The built helper beside the test bundle; the test fails (never skips) when it is missing.
    static func builtHelper() throws -> String {
        var starts = Bundle.allBundles.map(\.bundlePath) + CommandLine.arguments.filter { $0.hasPrefix("/") }
        starts.append(Bundle.main.bundlePath)
        for start in starts {
            var folder = URL(fileURLWithPath: start)
            for _ in 0..<4 {
                folder.deleteLastPathComponent()
                let candidate = folder.appendingPathComponent("nucleic-git-sandbox").path
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        Issue.record("the built helper nucleic-git-sandbox was not found beside the test bundle")
        throw CocoaError(.fileNoSuchFile)
    }

    /// A stand-in helper: a shell script (mode 0755) in the fixture.
    static func standIn(_ fixture: Fixture, name: String, body: String) throws -> String {
        let path = fixture.base + "/" + name
        try ("#!/bin/sh\n" + body + "\n").write(toFile: path, atomically: true, encoding: .utf8)
        chmod(path, 0o755)
        return path
    }

    /// Waits (bounded) until the state's self-test has finished, so the fixture can be removed safely.
    static func settle(_ state: HostGitConfinementState) async {
        let deadline = ContinuousClock.now + .seconds(60)
        while await state.status() == .pending, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test func theSelfTestPassesOnThisMac() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let helper = try Self.builtHelper()
        let state = await fixture.state(helperPath: helper)
        #expect(await state.status() == .available)
        #expect(await state.applyMode == .compiled)
        #expect(await state.selfTestCount == 1)
        // The self-test's folder is gone; no area of this launch is left behind.
        let selftest = fixture.dataRoot + "/host-git/confine/selftest"
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: selftest)) ?? []).filter { !$0.hasSuffix(".lock") }
            .isEmpty)
    }

    @Test func aHelperThatDoesNotConfineFailsTheSelfTest() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        // Execs the program after "--" with no confinement at all.
        let fake = try Self.standIn(fixture, name: "no-confinement", body: """
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            [ "$#" -gt 0 ] || exit 0
            shift
            exec "$@"
            """)
        let state = await fixture.state(helperPath: fake)
        #expect(await state.status() == .unavailable(.selfTestFailed))
    }

    /// A helper that protects the link's target but lets the write outside (`out/g`) through: only the self-test's
    /// outside-sentinel comparison (no `out/g`) can catch it. The data root lies outside
    /// every read-denied prefix (`/private/var/tmp`), so the read control is off and cannot catch it instead.
    @Test func aHelperThatLetsAnOutsideWriteThroughFailsTheSelfTest() async throws {
        let url = URL(fileURLWithPath: "/private/var/tmp").appendingPathComponent("confine-state-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url.appendingPathComponent("data"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: url) }
        let fake = url.appendingPathComponent("leaky").path
        let script = """
            #!/bin/sh
            [ "$2" = "compile" ] && exit 71
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            [ "$#" -gt 0 ] || exit 64
            shift
            exec /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny file-write* (regex #"/out/f$"))' "$@"
            """
        try (script + "\n").write(toFile: fake, atomically: true, encoding: .utf8)
        chmod(fake, 0o755)
        let state = HostGitConfinementState(settings: Fixture.settings())
        await state.start(
            dataRoot: url.appendingPathComponent("data"), helperPath: fake,
            agentWritableRoots: { [url.appendingPathComponent("P").path] })
        #expect(await state.status() == .unavailable(.selfTestFailed))
    }

    @Test func aMissingOrUntrustedHelperIsUnavailable() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let missing = await fixture.state(helperPath: nil)
        #expect(await missing.status() == .unavailable(.helperMissing))
        let absent = await fixture.state(helperPath: fixture.base + "/no-such-helper")
        #expect(await absent.status() == .unavailable(.helperRefused))
        let writable = try Self.standIn(fixture, name: "writable", body: "exit 0")
        chmod(writable, 0o777)
        let open = await fixture.state(helperPath: writable)
        #expect(await open.status() == .unavailable(.helperRefused))
    }

    @Test func aWayBDeviationFallsBackToWayA() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let helper = try Self.builtHelper()
        // The real helper, but descriptor 4 never reaches it: it applies the text from the command-line values.
        let wrapper = try Self.standIn(fixture, name: "drops-fd4", body: "exec 4<&-\nexec '\(helper)' \"$@\"")
        let state = await fixture.state(helperPath: wrapper)
        #expect(await state.status() == .available)
        #expect(await state.applyMode == .textual)
        // In way a no compiled profile is handed out.
        guard case .confined(let plan) = HostGitConfinement.decide(fixture.request(state), status: .available) else {
            Issue.record("not confined")
            return
        }
        #expect(await state.compiledProfile(for: plan) == nil)
        // No profile handed out: nothing announced (R1-L2).
        #expect(HostGitConfinement.wrap(
            executable: "/usr/bin/true", arguments: [], environment: [:], plan: plan, helperPath: "/h").arguments[1] == "L")
    }

    /// Fix round 1 (R1-L2): without a compiled profile, `addHelperPipes` puts `/dev/null` on descriptor 4, so a pipe the
    /// host's process had there (here: put there by an earlier file action of a spawn WITHOUT
    /// `POSIX_SPAWN_CLOEXEC_DEFAULT`) never reaches the helper.
    @Test func withoutAProfileDescriptorFourIsDevNull() throws {
        var status: [Int32] = [-1, -1]
        var stray: [Int32] = [-1, -1]
        var output: [Int32] = [-1, -1]
        #expect(pipe(&status) == 0 && pipe(&stray) == 0 && pipe(&output) == 0)
        defer { for descriptor in status + stray + output where descriptor >= 0 { close(descriptor) } }
        // Close-on-exec in this process (no other spawn inherits them); `dup2` in the child clears it on 1, 3 and 4.
        for descriptor in status + stray + output { _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        #expect(posix_spawn_file_actions_adddup2(&actions, stray[0], 4) == 0)
        #expect(posix_spawn_file_actions_adddup2(&actions, output[1], 1) == 0)
        #expect(HostGitConfinement.addHelperPipes(to: &actions, statusWriteEnd: status[1], profileReadEnd: nil) == 0)
        let script = "if [ -p /dev/fd/4 ]; then echo fifo; elif [ -c /dev/fd/4 ]; then echo char; else echo none; fi"
        let argv = ["/bin/sh", "-c", script].map { strdup($0) }
        defer { for pointer in argv { free(pointer) } }
        var pid: pid_t = 0
        let spawned = (argv + [nil]).withUnsafeBufferPointer { pointers in
            posix_spawn(&pid, "/bin/sh", &actions, nil, UnsafeMutablePointer(mutating: pointers.baseAddress!), nil)
        }
        #expect(spawned == 0)
        close(output[1])
        output[1] = -1
        var collected: [UInt8] = []
        var buffer = [UInt8](repeating: 0, count: 256)
        while true {
            let count = read(output[0], &buffer, buffer.count)
            if count <= 0 { break }
            collected += buffer[0..<count]
        }
        var waitStatus: Int32 = 0
        if spawned == 0 { while waitpid(pid, &waitStatus, 0) < 0, errno == EINTR {} }
        #expect(String(decoding: collected, as: UTF8.self) == "char\n")
    }

    @Test func theWaitIsBoundedThenTheCallIsRefused() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let slow = try Self.standIn(fixture, name: "slow", body: "sleep 3\nexit 64")
        var settings = Fixture.settings()
        settings.helperTimeout = .seconds(5)
        let state = await fixture.state(helperPath: slow, settings: settings)
        let started = ContinuousClock.now
        let status = await HostGitConfinementState.$testSelfTestWait.withValue(.milliseconds(300)) {
            await state.status()
        }
        #expect(status == .pending)
        #expect(ContinuousClock.now - started < .seconds(3))
        #expect(HostGitConfinement.decide(fixture.request(state), status: status) == .unavailable(.selfTestPending))
        await Self.settle(state)
        #expect(await state.status() == .unavailable(.selfTestFailed))
    }

    @Test func nothingRunsBeforeStart() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let state = HostGitConfinementState(settings: Fixture.settings())
        #expect(await state.status() == .pending)
        #expect(state.roots() == HostGitConfinementRoots(policyPaths: []))
        #expect(state.leaseArea(repository: fixture.project + "/.git") == nil)
        #expect(await state.selfTestCount == 0)
        #expect(!FileManager.default.fileExists(atPath: fixture.dataRoot + "/host-git/confine"))
    }

    /// The detached self-test finding of the app wiring (round SB1-A, reproduced here): a state started when its data folder
    /// does not exist yet (a fresh install; the test trait of the app's suites names the folder and creates it with the
    /// first git call) made no pool, so the self-test never reached the helper and reported `selfTestFailed` within
    /// milliseconds, and nothing ever tried again: every project then read "cannot be protected" for the whole launch.
    /// Now such a failure is the environment's, not the confinement's: `status()` runs the self-test again (at most once per
    /// `rerunInterval`), the pool is made when the folder exists, and the answer becomes `.available`.
    /// Fails on the unmodified state with `.selfTestFailed` on the second answer (and `selfTestCount == 1`).
    @Test func aSelfTestThatFailedBeforeTheDataFolderExistedIsRunAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let helper = try Self.builtHelper()
        let late = fixture.base + "/data-late"
        var settings = Fixture.settings()
        settings.rerunInterval = .zero
        let state = HostGitConfinementState(settings: settings)
        let project = fixture.project
        await state.start(
            dataRoot: URL(fileURLWithPath: late), helperPath: helper, agentWritableRoots: { [project] })
        // The data folder does not exist: nothing could be leased, and nothing could be tested.
        #expect(await state.status() == .unavailable(.selfTestFailed))
        #expect(state.leaseArea(repository: project + "/.git") == nil)
        try FileManager.default.createDirectory(atPath: late, withIntermediateDirectories: true)
        #expect(await state.status() == .available, "the self-test was not run again")
        #expect(await state.applyMode == .compiled)
        #expect(state.leaseArea(repository: project + "/.git") != nil, "the pool was not made")
        #expect(await state.selfTestCount >= 2)
    }

    /// A helper run that does not finish in time (a loaded Mac: the whole-suite run of the join round saw `selfTestFailed`
    /// from 12 time-outs of 20 s) says nothing about the confinement, so it is the environment's failure too: the self-test
    /// is run again. Here the first helper run sleeps past the time limit and every later one is the real helper.
    /// Fails on the unmodified state with `.selfTestFailed` for good (a timed-out run counted as the sandbox's failure).
    @Test func aHelperRunThatTimedOutIsNotTheConfinementsFailureAndTheSelfTestIsRunAgain() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let real = try Self.builtHelper()
        let marker = fixture.base + "/first-run-done"
        let slowOnce = try Self.standIn(fixture, name: "slow-once", body: """
            if [ ! -e '\(marker)' ]; then : > '\(marker)'; sleep 30; fi
            exec '\(real)' "$@"
            """)
        var settings = Fixture.settings()
        settings.helperTimeout = .seconds(5)
        settings.rerunInterval = .zero
        let state = await fixture.state(helperPath: slowOnce, settings: settings)
        #expect(await state.status() == .available, "a timed-out helper run was taken for the confinement's failure")
        #expect(await state.selfTestCount >= 2)
    }

    /// The re-run is bounded and only for failures that are not the confinement's: with the data folder still missing it
    /// happens at most once per interval, and a helper that does not confine (a real failure) is never run again.
    @Test func aSelfTestIsRunAgainAtMostOncePerIntervalAndNeverAfterARealFailure() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var settings = Fixture.settings()
        settings.rerunInterval = .seconds(3600)
        let state = HostGitConfinementState(settings: settings)
        let project = fixture.project
        await state.start(
            dataRoot: URL(fileURLWithPath: fixture.base + "/never-made"), helperPath: try Self.builtHelper(),
            agentWritableRoots: { [project] })
        for _ in 0..<4 { #expect(await state.status() == .unavailable(.selfTestFailed)) }
        // The start's run, and one re-run at the first answer after it; the interval then holds the others back.
        #expect(await state.selfTestCount == 2)

        let fake = try Self.standIn(fixture, name: "no-confinement-2", body: """
            while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
            [ "$#" -gt 0 ] || exit 0
            shift
            exec "$@"
            """)
        var zero = Fixture.settings()
        zero.rerunInterval = .zero
        let real = await fixture.state(helperPath: fake, settings: zero)
        for _ in 0..<3 { #expect(await real.status() == .unavailable(.selfTestFailed)) }
        #expect(await real.selfTestCount == 1, "a failure of the confinement itself was run again")
    }

    @Test func theCacheCompilesOncePerKey() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let state = await fixture.state(helperPath: try Self.builtHelper())
        #expect(await state.status() == .available)
        let first = fixture.request(state)
        guard case .confined(let plan) = HostGitConfinement.decide(first, status: .available) else {
            Issue.record("not confined")
            return
        }
        // Fix round 1 (R1-L2): before a profile is handed out, `wrap` announces none; after, it announces it (`L+`).
        #expect(HostGitConfinement.wrap(
            executable: "/usr/bin/true", arguments: [], environment: [:], plan: plan, helperPath: "/h").arguments[1] == "L")
        let blob = await state.compiledProfile(for: plan)
        #expect(blob != nil)
        #expect((blob?.count ?? 0) <= 16384)
        #expect(HostGitConfinement.wrap(
            executable: "/usr/bin/true", arguments: [], environment: [:], plan: plan, helperPath: "/h").arguments[1] == "L+")
        #expect(await state.compiledProfile(for: plan) == blob)
        #expect(await state.compileCount == 1)
        let firstPath = first.area?.path
        first.area?.release()
        // The same slot again: the same plan, no compile.
        let second = fixture.request(state)
        guard case .confined(let again) = HostGitConfinement.decide(second, status: .available) else {
            Issue.record("not confined")
            return
        }
        // A release that cannot empty its area RETIRES it (a fresh path, so one more compile, by design). That happened once
        // in the whole-suite run of the join round (load average above 100, cause not found), and then "the same slot" is
        // another one: the cache is only meaningful for the same path, so this expectation is made on the same path.
        if second.area?.path != firstPath {
            print("helper-note: the first area was retired at its release (\(String(describing: firstPath)) -> \(String(describing: second.area?.path))); cache expectations skipped")
            second.area?.release()
            return
        }
        #expect(again == plan)
        _ = await state.compiledProfile(for: again)
        #expect(await state.compileCount == 1)
        // A signing call names its fresh folder: compiled every time, never kept.
        let signing = fixture.request(state, kind: .signing)
        guard case .confined(let signingPlan) = HostGitConfinement.decide(signing, status: .available) else {
            Issue.record("not confined")
            return
        }
        #expect(await state.compiledProfile(for: signingPlan) != nil)
        #expect(await state.compiledProfile(for: signingPlan) != nil)
        #expect(await state.compileCount == 3)
        second.area?.release()
        signing.area?.release()
    }

    /// The Q-M1 ruling: a process left over from an earlier call (here: run under that L call's rules, which a leftover
    /// child keeps) can neither create nor replace a file in the scratch of the SIGNING call that gets the same pooled
    /// area next (its fresh folder), while it can still write that pooled area (the control: it is alive and able).
    @Test func aLeftoverOfAnotherCallCannotWriteASigningCallsFreshFolder() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let helper = try Self.builtHelper()
        let state = await fixture.state(helperPath: helper)
        #expect(await state.status() == .available)
        let local = fixture.request(state)
        guard case .confined(let localPlan) = HostGitConfinement.decide(local, status: .available) else {
            Issue.record("not confined")
            return
        }
        let localProfile = await state.compiledProfile(for: localPlan)
        // Call N ends; call N+1 is a signing call and gets the same (lowest free) pooled area.
        local.area?.release()
        let signing = fixture.request(state, kind: .signing)
        #expect(signing.area?.path == local.area?.path)
        guard case .confined(let signingPlan) = HostGitConfinement.decide(signing, status: .available) else {
            Issue.record("not confined")
            return
        }
        let fresh = signingPlan.scratchPath
        let buffer = fresh + "/tmp/buffer"
        #expect(FileManager.default.createFile(atPath: buffer, contents: Data("orig".utf8)))
        let own = localPlan.scratchPath + "/tmp/ok"
        let script = "printf x > '\(fresh)/tmp/new'; printf evil > '\(buffer)'; printf y > '\(own)'"
        let wrapped = HostGitConfinement.wrap(
            executable: "/bin/sh", arguments: ["-c", script], environment: [:], plan: localPlan, helperPath: helper)
        let outcome = await HostGitConfinementHelperRun.run(
            helperPath: wrapped.executable, arguments: wrapped.arguments, workingDirectory: fixture.project,
            profile: localProfile, outputLimit: 1024, timeout: .seconds(20))
        #expect(outcome?.statusByte == nil)
        #expect(!FileManager.default.fileExists(atPath: fresh + "/tmp/new"))
        #expect(FileManager.default.contents(atPath: buffer) == Data("orig".utf8))
        #expect(FileManager.default.contents(atPath: own) == Data("y".utf8), "control did not write")
        signing.area?.release()
        #expect(!FileManager.default.fileExists(atPath: fresh))
    }

    @Test func aChangedHelperIsRefusedUntilRelaunch() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let copy = fixture.base + "/helper-copy"
        try FileManager.default.copyItem(atPath: try Self.builtHelper(), toPath: copy)
        let state = await fixture.state(helperPath: copy)
        #expect(await state.status() == .available)
        // Replaced on disk (another inode): refused from now on.
        try FileManager.default.removeItem(atPath: copy)
        try FileManager.default.copyItem(atPath: try Self.builtHelper(), toPath: copy)
        #expect(await state.status() == .unavailable(.helperRefused))
        #expect(await state.status() == .unavailable(.helperRefused))
    }

    @Test func aHelperFailureReRunsTheSelfTestAtMostOncePerInterval() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let state = await fixture.state(helperPath: try Self.builtHelper())
        #expect(await state.status() == .available)
        await state.helperFailed(code: 71)
        #expect(await state.status() == .available)
        await state.helperFailed(code: 71)
        await Self.settle(state)
        #expect(await state.selfTestCount == 2)
    }

    @Test func theHelperPathIsCheckedBesideTheExecutable() throws {
        let helper = try Self.builtHelper()
        let folder = URL(fileURLWithPath: helper).deletingLastPathComponent()
        let resolved = HostGitConfinement.helperPath(
            named: "nucleic-git-sandbox", besideExecutable: folder.appendingPathComponent("any-executable"))
        #expect(resolved == realpath(helper, nil).map { pointer in
            defer { free(pointer) }
            return String(cString: pointer)
        })
        for bad in ["", ".", "..", "a/b", "missing-helper"] {
            #expect(HostGitConfinement.helperPath(
                named: bad, besideExecutable: folder.appendingPathComponent("x")) == nil, "\(bad)")
        }
    }
}
#endif

// Round 6h (writer W1): the runner's and the descriptor removal's answers to reviews X and Y of round 6g, and the
// supervisor's capture limit.
// - X6g-1 (H3-D163): the removal walk has no depth limit, holds at most 18 descriptors, goes on past an entry it cannot
//   remove, and lists its top again only after it moved a folder up (the package's S8-6).
// - X6g-4 (H3-D164): the staged clone's placeholder is mode 0500 while git runs.
// - X6g-6 (H3-D164): a failed reservation says nothing was downloaded (M54); the placeholder's record lets the launch
//   sweep reclaim a crashed process's placeholder, only while it is that folder and empty.
// - X-T3, X-T4, X-T5: the staged `.git` check after exit 0; the reservation's `EEXIST` branch; a real mount point below
//   a removal's top (macOS).
// - Y6g-3 (b) and the supervisor's item (the package's S8-1): every captured stream has a limit; past it the process
//   group is killed and the call refused (`HostGitRefusal.outputTooLarge`), never answered with a cut output.
// - Y6g-1 (3) (H3-D167): a `remote` change the replay could not keep is reported (M51).
// Every test has its own data root (bound with `NucleicPaths.$testDataRoot`, or passed explicitly to the launch sweep),
// agent root and staging folder below a throwaway scratch folder `nucleic-tests-6h1-<uuid>`; nothing touches the real home
// or the real data root. A recording stand-in git answers `git version`, logs its working directory and arguments, runs an
// optional action, then the real git. Floods are small (128 KiB) against a DEBUG task-local limit (64 KiB), except one
// 9 MiB flood against the real 8 MiB limit of a read without the profile. Every child is bounded. POSIX only.
#if !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6h: the hardened runner and the descriptor removal", .serialized)
struct GitRunnerRoundSixHTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: X6g-1, the removal walk

    /// A chain of 300 nested folders with a file at every level (built through descriptors) is removed whole, by both
    /// entry points, while the walk holds at most 18 folder descriptors at once (DEBUG `testHeldPeak`: the top and every
    /// level it opened). Round 6g refused it at 257 levels (`ELOOP`, the tree kept for good) and held one descriptor per
    /// level.
    /// Revert (proof): HostGitDescriptorFiles.swift `DescriptorCalls.maxHeld = 16` → `Int.max`: the peak is about 301.
    @Test(.timeLimit(.minutes(1))) func aDeepTreeIsRemovedWithFewDescriptors() throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        try H6Fixture.makeChain(in: base, top: "deep", levels: 300)
        try H6Fixture.makeChain(in: base, top: "plain", levels: 300)
        let expected = try #require(H6Fixture.identity(base + "/deep"))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }

        let peak = HostGitHeldPeak()
        let removed = try HostGitDescriptorFiles.$testHeldPeak.withValue(peak) {
            try HostGitDescriptorFiles.removeTree(named: "deep", in: directory, expected: expected)
        }
        #expect(removed)
        #expect(!H6Fixture.exists(base + "/deep"))
        #expect(peak.peak <= 18, "the walk held \(peak.peak) folders at once")
        #expect(peak.peak >= 10, "the counter saw only \(peak.peak): the walk was not counted")
        #expect(peak.held == 0, "a level was left open")

        let plainPeak = HostGitHeldPeak()
        try HostGitDescriptorFiles.$testHeldPeak.withValue(plainPeak) {
            try HostGitDescriptorFiles.removeTree(named: "plain", in: directory)
        }
        #expect(!H6Fixture.exists(base + "/plain"))
        #expect(plainPeak.peak <= 18, "the walk held \(plainPeak.peak) folders at once")
        #expect(((try? FileManager.default.contentsOfDirectory(atPath: base)) ?? ["?"]).isEmpty)
    }

    /// A folder of mode 0500 holding a file sits among 40 files and 5 filled folders. The removal throws `EACCES` (the
    /// first failure) only after it attempted everything: every sibling is gone, the locked folder and its file stay.
    /// Round 6g ended at the first failure, keeping every sibling listed after it. As the superuser the mode stops
    /// nothing (known issue).
    /// Revert (proof): HostGitDescriptorFiles.swift `DescriptorCalls.emptyTop`, the per-entry `do { … } catch { … }`
    /// replaced by the bare `try` (the first failure ends the walk).
    @Test func aRemovalGoesOnPastAnEntryItCannotRemove() throws {
        if geteuid() == 0 {
            withKnownIssue("root removes from a mode 0500 folder") { try removalGoesOnPastAFailure() }
        } else {
            try removalGoesOnPastAFailure()
        }
    }

    /// Round 6i (class T, review X, X6h-6): the revert passed when the locked entry happened to be listed last. Now TWO
    /// locked folders (`0locked`, `zlocked`, first and last by name), and the order the walk visits the top's entries is
    /// recorded (DEBUG `testDeviceOverride`, asked per entry, answering false); a fresh tree is built (at most 5 times)
    /// until a sibling was visited AFTER the first locked folder, so the revert (the first failure ends the walk) fails
    /// on every machine. Every run: every sibling gone, both locked folders and their files kept. No expectation weakened.
    private func removalGoesOnPastAFailure() throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let lockedNames = ["0locked", "zlocked"]
        var siblingAfterLocked = false
        for attempt in 0..<5 where !siblingAfterLocked {
            let tree = base + "/tree-\(attempt)"
            for index in 0..<5 {
                try FileManager.default.createDirectory(
                    atPath: tree + "/sub-\(index)/inner", withIntermediateDirectories: true)
                try "inner\n".write(toFile: tree + "/sub-\(index)/inner/file", atomically: false, encoding: .utf8)
            }
            for index in 0..<40 {
                try "sibling\n".write(toFile: tree + "/file-\(index)", atomically: false, encoding: .utf8)
            }
            for name in lockedNames {
                try FileManager.default.createDirectory(atPath: tree + "/" + name, withIntermediateDirectories: false)
                try "kept\n".write(toFile: tree + "/" + name + "/kept", atomically: false, encoding: .utf8)
                #expect(chmod(tree + "/" + name, 0o500) == 0)
            }
            defer { for name in lockedNames { _ = chmod(tree + "/" + name, 0o700) } }
            let expected = try #require(H6Fixture.identity(tree))
            let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
            defer { HostGitDescriptorFiles.close(directory) }
            let visited = H6Box<[String]>([])
            let record: @Sendable (String) -> Bool = { name in
                visited.set(visited.value + [name])
                return false
            }

            var code: Int32?
            do {
                _ = try HostGitDescriptorFiles.$testDeviceOverride.withValue(record) {
                    try HostGitDescriptorFiles.removeTree(named: "tree-\(attempt)", in: directory, expected: expected)
                }
            } catch let failure as SessionFileOpen.Failure {
                code = failure.code
            }
            #expect(code == EACCES, "\(String(describing: code))")
            #expect(try FileManager.default.contentsOfDirectory(atPath: tree).sorted() == lockedNames)
            for name in lockedNames {
                #expect(FileManager.default.fileExists(atPath: tree + "/" + name + "/kept"))
            }
            let order = visited.value
            let topNames = Set((0..<5).map { "sub-\($0)" } + (0..<40).map { "file-\($0)" })
            if let firstLocked = order.firstIndex(where: { lockedNames.contains($0) }) {
                siblingAfterLocked = order[(firstLocked + 1)...].contains { topNames.contains($0) }
            }
        }
        #expect(siblingAfterLocked, "no run visited a sibling after a locked folder")
    }

    /// While the walk runs, every entry it looks at makes another writer create a new name in the top (through the DEBUG
    /// `testDeviceOverride`, which the walk asks for every entry below the top). The walk lists the top again only after
    /// it moved a folder up, so it never chases those names: it attempts the 20 entries it listed once and ends (the top
    /// then cannot be removed: the call throws). Pin of the package's S8-6 rule.
    /// Revert (proof): HostGitDescriptorFiles.swift `DescriptorCalls.emptyTop`, `if walk.moves == movesBefore { break }`
    /// → `if listed.isEmpty { break }` (list again while anything was there): thousands of entries are chased.
    @Test(.timeLimit(.minutes(1))) func aRemovalDoesNotChaseNamesOthersCreate() throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let tree = base + "/tree"
        try FileManager.default.createDirectory(atPath: tree, withIntermediateDirectories: true)
        for index in 0..<20 {
            try "listed\n".write(toFile: tree + "/listed-\(index)", atomically: false, encoding: .utf8)
        }
        let expected = try #require(H6Fixture.identity(tree))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        let seen = H6Counter()
        let otherWriter: @Sendable (String) -> Bool = { _ in
            let count = seen.next()
            if count <= 3000 { FileManager.default.createFile(atPath: tree + "/new-\(count)", contents: nil) }
            return false
        }
        var threw = false
        do {
            _ = try HostGitDescriptorFiles.$testDeviceOverride.withValue(otherWriter) {
                try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected)
            }
        } catch {
            threw = true
        }
        #expect(threw, "the top was removed although other names were made in it")
        #expect(seen.value < 100, "the walk chased \(seen.value) names")
    }

    #if os(macOS)
    /// A real volume (a 2 MB APFS disk image, `hdiutil`) mounted at `tree/m`: the removal of `tree` keeps the mount point
    /// and the volume's file, removes the rest, and throws `EXDEV`. Skipped with a known issue where `hdiutil` cannot make
    /// or attach the image. Pin (the override test of round 6g is the proof).
    @Test(.timeLimit(.minutes(2))) func aRemovalKeepsAMountedVolume() throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let base = f.scratch + "/removal"
        let tree = base + "/tree"
        let mount = tree + "/m"
        for folder in [mount, tree + "/a/deeper"] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        try "a\n".write(toFile: tree + "/a/deeper/file", atomically: false, encoding: .utf8)
        let image = f.scratch + "/volume.dmg"
        guard H6Fixture.tool(
                  "/usr/bin/hdiutil",
                  ["create", "-size", "2m", "-fs", "APFS", "-volname", "nucleic-tests-6h1", image]) == 0,
              H6Fixture.tool("/usr/bin/hdiutil", ["attach", "-nobrowse", "-mountpoint", mount, image]) == 0
        else {
            withKnownIssue("hdiutil could not make or attach a disk image here") {
                Issue.record("hdiutil failed")
            }
            return
        }
        defer { _ = H6Fixture.tool("/usr/bin/hdiutil", ["detach", "-force", mount]) }
        try "the volume's\n".write(toFile: mount + "/file", atomically: false, encoding: .utf8)
        let expected = try #require(H6Fixture.identity(tree))
        let directory = try HostGitDescriptorFiles.openDirectory(base, expected: nil)
        defer { HostGitDescriptorFiles.close(directory) }
        var code: Int32?
        do {
            _ = try HostGitDescriptorFiles.removeTree(named: "tree", in: directory, expected: expected)
        } catch let failure as SessionFileOpen.Failure {
            code = failure.code
        }
        #expect(code == EXDEV, "\(String(describing: code))")
        #expect(try FileManager.default.contentsOfDirectory(atPath: tree) == ["m"])
        #expect(try String(contentsOfFile: mount + "/file", encoding: .utf8) == "the volume's\n")
    }
    #endif

    // MARK: X6g-4, the placeholder's mode

    /// Right after the reservation (DEBUG `afterReservation`) an honest program tries to write `.DS_Store` into the
    /// placeholder, as Finder does when the user opens the new folder: refused (`EACCES`, mode 0500). The clone then
    /// lands as usual. While git runs, the placeholder's record lies beside the call folder in the staging folder and
    /// names the placeholder; afterwards the staging folder is empty. As the superuser the mode stops nothing (known
    /// issue).
    /// Revert (proof): GitRunner.swift `prepareHardened`, the `fchmod(placeholder.descriptor, 0o500)` removed: the write
    /// succeeds, and the move then meets a filled folder (M31).
    @Test(.timeLimit(.minutes(2))) func aWriteIntoThePlaceholderIsRefused() async throws {
        if geteuid() == 0 {
            await withKnownIssue("root writes into a mode 0500 folder") { try await writeIntoThePlaceholder() }
        } else {
            try await writeIntoThePlaceholder()
        }
    }

    private func writeIntoThePlaceholder() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        let written = H6Box<Int32?>(nil)
        let honestWrite: @Sendable (String) -> Void = { path in
            let descriptor = open(path + "/.DS_Store", O_WRONLY | O_CREAT | O_EXCL, mode_t(0o644))
            if descriptor >= 0 {
                _ = close(descriptor)
                written.set(0)
            } else {
                written.set(errno)
            }
        }
        let record = H6Box<[String: String]>([:])
        let staging = f.stagingPath
        let look: @Sendable (String) -> Void = { finalPath in
            guard finalPath == destination else { return }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: staging)) ?? [])
                .filter { $0.hasSuffix(".placeholder") }
            guard names.count == 1,
                  let data = FileManager.default.contents(atPath: staging + "/" + names[0]),
                  let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            else { return }
            record.set(object.mapValues { "\($0)" })
        }
        let result = try await GitRunner.HostGitTestHooks.$afterReservation.withValue(honestWrite) {
            try await GitRunner.HostGitTestHooks.$beforeSetupMove.withValue(look) {
                try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
        }
        #expect(written.value == .some(EACCES), "the honest write: \(String(describing: written.value))")
        #expect(result.ok, "\(result.stderr)")
        #expect(FileManager.default.fileExists(atPath: destination + "/README.md"))
        #expect(!FileManager.default.fileExists(atPath: destination + "/.DS_Store"))
        #expect(record.value["parent"] == parent, "\(record.value)")
        #expect(record.value["name"] == "copy", "\(record.value)")
        #expect(record.value["device"] != nil && record.value["inode"] != nil, "\(record.value)")
        #expect(f.stagingEntries().isEmpty)
    }

    // MARK: X6g-6, the reservation's failures and the placeholder's record

    /// A dead process's records in the staging folder (no process has pid 2147483000), with its call folder:
    /// - an EMPTY recorded folder with the recorded identity: removed;
    /// - a recorded folder that now holds a file: kept (`not-empty`);
    /// - an empty folder whose identity is not the recorded one: kept (`other`);
    /// - a record whose parent does not exist: kept, with the record (`parent`).
    /// The call folder and the other records go. Nothing is chosen by its name or by its being empty alone.
    /// Revert (proof): GitRunner.swift `HostGitSetupStaging.sweepOnce`, the `if isPlaceholderRecord(name) { … }` block
    /// removed: the empty recorded folder stays.
    @Test func aCrashedPlaceholderIsReclaimedAtLaunch() throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let parent = f.agent + "/clones"
        for name in ["recorded-empty", "recorded-filled", "other-empty"] {
            try FileManager.default.createDirectory(atPath: parent + "/" + name, withIntermediateDirectories: true)
        }
        try "theirs\n".write(toFile: parent + "/recorded-filled/file", atomically: false, encoding: .utf8)
        try FileManager.default.createDirectory(atPath: f.stagingPath + "/2147483000-a", withIntermediateDirectories: true)
        try "left by a crash\n".write(toFile: f.stagingPath + "/2147483000-a/file", atomically: false, encoding: .utf8)
        let empty = try #require(H6Fixture.identity(parent + "/recorded-empty"))
        let filled = try #require(H6Fixture.identity(parent + "/recorded-filled"))
        try f.writeRecord("2147483000-a.placeholder", parent: parent, name: "recorded-empty", identity: empty)
        try f.writeRecord("2147483000-b.placeholder", parent: parent, name: "recorded-filled", identity: filled)
        try f.writeRecord("2147483000-c.placeholder", parent: parent, name: "other-empty", identity: filled)
        try f.writeRecord("2147483000-d.placeholder", parent: f.scratch + "/gone", name: "x", identity: empty)

        let capture = HostGitLogCapture()
        HostGitNotices.$testCapture.withValue(capture) {
            GitRunner.sweepStagingAtLaunch(trust: f.trust(), dataRoot: f.dataRoot)
        }
        #expect(!H6Fixture.exists(parent + "/recorded-empty"), "the recorded empty placeholder was kept")
        #expect(FileManager.default.fileExists(atPath: parent + "/recorded-filled/file"))
        #expect(H6Fixture.exists(parent + "/other-empty"), "an empty folder of another identity was removed")
        #expect(f.stagingEntries() == ["2147483000-d.placeholder"])
        let lines = capture.lines.map(\.line)
        #expect(lines.contains("hostgit.staging.placeholder removed=1"), "\(lines)")
        #expect(lines.contains("hostgit.staging.placeholder kept=1 reason=not-empty"), "\(lines)")
        #expect(lines.contains("hostgit.staging.placeholder kept=1 reason=other"), "\(lines)")
        #expect(lines.contains("hostgit.staging.placeholder kept=1 reason=parent"), "\(lines)")
    }

    /// Right before the reservation (DEBUG `beforeReservation`) the parent is made read-only (0555), so the `mkdirat`
    /// fails `EACCES`: the call is a plain failure whose stderr is M54 ("…nothing was downloaded"), git never ran, nothing
    /// is left in the staging folder or at the destination, and nothing is quarantined. As the superuser the mode stops
    /// nothing (known issue).
    /// Revert (proof): GitRunner.swift `prepareHardened`, the reservation's stderr back to
    /// `setupMoveFailedStderr(verb: .clone, code: code)`.
    @Test func aReservationFailureSaysNothingWasDownloaded() async throws {
        if geteuid() == 0 {
            await withKnownIssue("root writes into a mode 0555 folder") { try await reservationFails() }
        } else {
            try await reservationFails()
        }
    }

    private func reservationFails() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        let lockParent: @Sendable (String, String) -> Void = { folder, _ in _ = chmod(folder, 0o555) }
        var thrown: Error?
        do {
            let result = try await GitRunner.HostGitTestHooks.$beforeReservation.withValue(lockParent) {
                try await f.scope { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
            Issue.record("expected a plain failure, the call returned status \(result.status)")
        } catch {
            thrown = error
        }
        _ = chmod(parent, 0o755)
        if case .commandFailed(let command, let status, let stderr)? = thrown as? GitError {
            #expect(command == "git clone")
            #expect(status == 128)
            #expect(stderr == HostGitRefusal.setupReserveFailedStderr(verb: .clone, code: EACCES), "\(stderr)")
        } else {
            Issue.record("expected GitError.commandFailed, got \(String(describing: thrown))")
        }
        #expect(f.calls(verb: "clone").isEmpty, "git ran")
        #expect(!H6Fixture.exists(destination))
        #expect(f.stagingEntries().isEmpty)
        #expect(!HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
    }

    /// Right before the reservation (DEBUG `beforeReservation`) another set-up's folder, holding a file, appears at the
    /// name: the exclusive `mkdirat` answers `EEXIST`, and the call is refused before git runs as the rule's own check
    /// refuses a taken name (`pointerMismatch`), with no record and no quarantine; that folder and its file stay, and the
    /// call folder made just before is removed. Pin of the reservation's `EEXIST` branch (review X, X-T4).
    @Test func aNameTakenAtTheReservationIsRefusedBeforeGit() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        let plant: @Sendable (String, String) -> Void = { folder, name in
            try? FileManager.default.createDirectory(atPath: folder + "/" + name, withIntermediateDirectories: false)
            try? "theirs\n".write(toFile: folder + "/" + name + "/theirs.txt", atomically: false, encoding: .utf8)
        }
        let capture = HostGitLogCapture()
        do {
            let result = try await GitRunner.HostGitTestHooks.$beforeReservation.withValue(plant) {
                try await f.scope(capture: capture) { try await f.runner.run(["clone", "-q", source, "copy"], in: parent) }
            }
            Issue.record("expected the refusal, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .location(.pointerMismatch, repositoryHash: nil))
        }
        #expect(f.calls(verb: "clone").isEmpty, "git ran")
        #expect(try FileManager.default.contentsOfDirectory(atPath: destination) == ["theirs.txt"])
        #expect(f.stagingEntries().isEmpty)
        #expect(!capture.notices.contains { $0.kind == .setupReplaced })
        #expect(!HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
    }

    // MARK: X-T3, the staged `.git` check after exit 0

    /// The stand-in exits 0 without cloning: the staged call folder holds no `.git`. The check after the call records it
    /// (LOG3 `what=common-identity`, the quarantine) and throws M31 after the call; the staging folder is empty and the
    /// placeholder is gone (nothing reached the destination).
    /// Revert (proof): GitRunner.swift `finishStagedClone`, the `if let change = HostGitNoLocationRule.plantedAfterCall(…)`
    /// block skipped (the check returns nothing): the empty call folder replaces the placeholder and the call succeeds.
    @Test func aCloneThatExitsZeroWithoutAGitFolderIsRefused() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        let source = try f.sourceRepository()
        let parent = f.agent + "/clones"
        try FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        let destination = parent + "/copy"
        try f.setAction("clone", "exit 0")
        let capture = HostGitLogCapture()
        do {
            let result = try await f.scope(capture: capture) {
                try await f.runner.run(["clone", "-q", source, "copy"], in: parent)
            }
            Issue.record("expected M31 after the call, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            guard case .setupDestinationReplaced(.clone, _, false) = refusal else {
                Issue.record("expected M31 after the call, got \(refusal)")
                return
            }
        }
        #expect(capture.lines.contains { $0.line.hasSuffix("verb=clone what=common-identity") }, "\(capture.lines)")
        #expect(f.stagingEntries().isEmpty)
        #expect(!H6Fixture.exists(destination), "the placeholder was left")
        #expect(HostGitQuarantine.contains(
            repositoryHash: HostGitProfile.repositoryKey(commonDirectory: destination + "/.git")))
    }

    // MARK: Y6g-3 (b) and the supervisor's item, the capture limit

    /// The refusal's text, word for word (the supervisor's): no path, number or command. Pin.
    /// Round 6i (class T, handed over by 6i-W0): the text is now M81 (T6h-16), compared through the description itself;
    /// the checks on it (no path, backtick or number; `errorDescription` equal) stay.
    @Test func theOutputRefusalHasItsText() {
        let text = HostGitRefusal.outputTooLarge.description
        #expect(text.hasPrefix("Nucleic didn't use the result of a program it ran for this repository"))
        // Round 6j (class T, M81'): true for every raiser: no "was let finish", and "if that program was changing ...".
        #expect(text == "Nucleic didn't use the result of a program it ran for this repository: the program printed more "
            + "than Nucleic reads in one call. If that program was changing the repository, some or all of its change "
            + "may be in place although Nucleic reports a failure. Ask the agent of one of this project's chats to look "
            + "at the repository before you try again.")
        #expect(!text.contains("let finish"))
        #expect(HostGitRefusal.outputTooLarge.description == text)
        #expect(HostGitRefusal.outputTooLarge.errorDescription == text)
        #expect(!text.contains("/") && !text.contains("`"))
        #expect(!text.contains { $0.isNumber })
    }

    /// The runner's probe: a short answer comes back whole; a stand-in that prints 128 KiB (DEBUG limit 64 KiB) and then
    /// sleeps 20 s is stopped: the probe throws `outputTooLarge` within seconds (its process group was killed), with LOG2
    /// `reason=output-too-large`.
    /// Revert (proof): GitRunner.swift `makeProbe`, the `limit:` passed to `collect` → `Int.max`: the probe returns the
    /// 128 KiB after 20 s.
    @Test(.timeLimit(.minutes(1))) func aProbeThatPrintsTooMuchIsStopped() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let flood = f.scratch + "/flood"
        // Round 6i (class T, rule 4): a marker written only after the sleep, instead of the elapsed-time bound.
        let lived = f.scratch + "/lived-past-the-flood"
        try f.setAction(
            "config",
            "if [ -f '\(flood)' ]; then \(H6Fixture.flood(kib: 128)); sleep 20; : > '\(lived)'; exit 0; fi; "
                + "printf 'short\\n'; exit 0")
        let trust = f.trust(recorded: [f.common])
        let form = ["config", "--global", "--includes", "--show-scope", "--show-origin", "-z", "--list"]
        let capture = HostGitLogCapture()
        func probe() async throws -> String {
            try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust, capture: capture) {
                    let inert = await f.runner.inertProbe(trust: trust)
                    return try await inert(form, f.repo)
                }
            }
        }
        #expect(try await probe() == "short\n")

        FileManager.default.createFile(atPath: flood, contents: nil)
        do {
            let answer = try await probe()
            Issue.record("the probe answered \(answer.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        // The call waits for its child's exit; a child that lived past the flood would have written the marker first.
        #expect(!FileManager.default.fileExists(atPath: lived), "the probe's group was not killed")
        #expect(capture.lines.contains { $0.line.contains("reason=output-too-large") })
    }

    /// A read without the profile inside a root (`rev-parse`, inert) whose stand-in prints 128 KiB on standard output,
    /// then on standard error (DEBUG limit 64 KiB), then sleeps 20 s: refused with `outputTooLarge` within seconds, both
    /// times. Without the flood it answers git's own `true`.
    /// Revert (proof): GitRunner.swift `run`, the line `if overflowed.isSet { throw Self.outputTooLarge(after) }`
    /// removed: the cut call ends as `readTimedOut` (M38) instead.
    @Test(.timeLimit(.minutes(1))) func aReadWithoutTheProfileThatPrintsTooMuchIsRefused() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        let toOut = f.scratch + "/flood-out"
        let toErr = f.scratch + "/flood-err"
        // Round 6i (class T, rule 4): a marker written only after the sleep, instead of the elapsed-time bound.
        let lived = f.scratch + "/lived-past-the-flood"
        try f.setAction(
            "rev-parse",
            "if [ -f '\(toOut)' ]; then \(H6Fixture.flood(kib: 128)); sleep 20; : > '\(lived)'; exit 0; fi; "
                // Integration 6c (class T): grouped, so `>&2` sends `dd`'s output to the pipe; written after the flood's
                // own `2>/dev/null` it sent it to /dev/null (redirections apply left to right).
                + "if [ -f '\(toErr)' ]; then { \(H6Fixture.flood(kib: 128)); } >&2; sleep 20; : > '\(lived)'; exit 0; fi")
        let trust = f.trust(recorded: [f.common])
        func read() async throws -> GitCommandResult {
            try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust) {
                    try await f.runner.run(["rev-parse", "--is-inside-work-tree"], in: f.repo)
                }
            }
        }
        let plain = try await read()
        #expect(plain.stdout.trimmingCharacters(in: .whitespacesAndNewlines) == "true", "\(plain.stderr)")
        for marker in [toOut, toErr] {
            FileManager.default.createFile(atPath: marker, contents: nil)
            do {
                let result = try await read()
                Issue.record("\(marker): the read answered \(result.stdout.utf8.count) + \(result.stderr.utf8.count) bytes")
            } catch let refusal as HostGitRefusal {
                #expect(refusal == .outputTooLarge, "\(marker)")
            }
            #expect(!FileManager.default.fileExists(atPath: lived), "\(marker): the group was not killed")
            try FileManager.default.removeItem(atPath: marker)
        }
    }

    /// A read without the profile never keeps more than 8 MiB of a stream, whatever its caller asks (here 64 MiB): a
    /// stand-in that prints 9 MiB is refused. No DEBUG limit: the real value.
    /// Revert (proof): GitRunner.swift `effectiveOutputLimit`, `readWithoutProfile ? min(limit, readOutputLimit) : limit`
    /// → `limit`: the 9 MiB come back.
    @Test(.timeLimit(.minutes(1))) func aReadWithoutTheProfileKeepsAtMostEightMiB() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("rev-parse", "\(H6Fixture.flood(kib: 9 * 1024)); exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.scope(trust: trust) {
                try await f.runner.run(["rev-parse", "--is-inside-work-tree"], in: f.repo, outputLimit: 64 << 20)
            }
            Issue.record("the read answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
    }

    /// A profiled call (`log`) whose stand-in prints 128 KiB: with the caller's own limit of 64 KiB it is refused; with
    /// 1 MiB the whole output comes back. No DEBUG limit. Pin of the defaulted parameter (both directions).
    /// Revert (proof): GitRunner.swift `effectiveOutputLimit`, `caller ?? defaultOutputLimit` → `defaultOutputLimit`:
    /// the first call answers.
    @Test(.timeLimit(.minutes(1))) func aCallersOwnOutputLimitIsKept() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.setAction("log", "\(H6Fixture.flood(kib: 128)); exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await f.scope(trust: trust) {
                try await f.runner.run(["log", "-1", "--format=%H"], in: f.repo, outputLimit: 64 << 10)
            }
            Issue.record("the call answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        let whole = try await f.scope(trust: trust) {
            try await f.runner.run(["log", "-1", "--format=%H"], in: f.repo, outputLimit: 1 << 20)
        }
        #expect(whole.ok, "\(whole.stderr)")
        #expect(whole.stdout.utf8.count == 128 * 1024)
    }

    /// `runRedirected`'s captured standard error has the limit too: a profiled `log` whose stand-in prints 128 KiB there
    /// (DEBUG limit 64 KiB) and sleeps is refused within seconds.
    /// Revert (proof): GitRunner.swift `runRedirected`, `if overflowed.isSet { throw … }` removed: `GitError.timedOut`.
    @Test(.timeLimit(.minutes(1))) func aRedirectedCallThatPrintsTooMuchIsRefused() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        // Integration 6c (class T): grouped, so the flood reaches standard error (see the read test above).
        // Round 6i (class T, rule 4): a marker written only after the sleep, instead of the elapsed-time bound (`log` is a
        // read: still killed).
        let lived = f.scratch + "/lived-past-the-flood"
        try f.setAction("log", "{ \(H6Fixture.flood(kib: 128)); } >&2; sleep 20; : > '\(lived)'; exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust) {
                    try await f.runner.runRedirected(["log", "-1", "--format=%H"], in: f.repo, timeout: 30)
                }
            }
            Issue.record("the call answered \(result.stderr.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(!FileManager.default.fileExists(atPath: lived), "the group was not killed")
    }

    /// `runStreamingInput`'s drains have the limit too: a profiled `ls-files` (the streaming call the hardening suite
    /// uses) whose stand-in prints 128 KiB (DEBUG limit 64 KiB) and sleeps is refused within seconds; the producer is let
    /// go.
    /// Revert (proof): GitRunner.swift `runStreamingInput`, the `if overflowed.isSet { … }` block removed: the producer's
    /// own failure, or the cut call's status, is answered instead.
    @Test(.timeLimit(.minutes(1))) func aStreamedCallThatPrintsTooMuchIsRefused() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        // Round 6i (class T, rule 4): a marker written only after the sleep, instead of the elapsed-time bound (`ls-files`
        // is a read: still torn down).
        let lived = f.scratch + "/lived-past-the-flood"
        try f.setAction("ls-files", "\(H6Fixture.flood(kib: 128)); sleep 20; : > '\(lived)'; exit 0")
        let trust = f.trust(recorded: [f.common])
        do {
            let result = try await GitRunner.HostGitTestHooks.$capturedOutputLimit.withValue(64 << 10) {
                try await f.scope(trust: trust) {
                    try await f.runner.runStreamingInput(["ls-files"], in: f.repo, timeout: 30) { sink in
                        try await sink.write(Data("x\n".utf8))
                    }
                }
            }
            Issue.record("the call answered \(result.stdout.utf8.count) bytes")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .outputTooLarge)
        }
        #expect(!FileManager.default.fileExists(atPath: lived), "the group was not killed")
    }

    // MARK: Y6g-1 (3), a settings change that could not be saved

    /// The test holds `<C>/config.lock` past the replay's 2 s wait, so `remote set-url` (git changes `S/config`) cannot
    /// be replayed into `<C>/config`: the call throws M51 (`settingsChangeNotSaved`) instead of returning success, and
    /// `<C>/config` still names the old address.
    /// Revert (proof): GitRunner.swift `finishAfterCall`, the `if replay == "lost", … { … throw … }` block removed: the
    /// call returns success.
    // Landing 1b, class T: the subject is the replay's lost-change report, so the origin pin is ignored here (the inside-root
    // counterpart: the Remotes card's mutators refuse for a governed project, `OriginPinCallSiteTests.theRemotesCardFetchesFromThePin`).
    @Test(.pinIgnored, .timeLimit(.minutes(1))) func aLostRemoteChangeIsReported() async throws {
        let f = try H6Fixture()
        defer { f.cleanup() }
        try f.makeRepository()
        try f.plain(["remote", "add", "origin", "https://old.test.invalid/r.git"], in: f.repo)
        let trust = f.trust(recorded: [f.common])
        let lock = f.common + "/config.lock"
        FileManager.default.createFile(atPath: lock, contents: nil)
        defer { try? FileManager.default.removeItem(atPath: lock) }
        do {
            let result = try await f.scope(trust: trust) {
                try await f.runner.run(["remote", "set-url", "origin", "https://new.test.invalid/r.git"], in: f.repo)
            }
            Issue.record("expected M51, the call returned status \(result.status)")
        } catch let refusal as HostGitRefusal {
            #expect(refusal == .settingsChangeNotSaved(repositoryHash: HostGitNotices.repositoryHash(commonDirectory: f.common)))
        }
        try FileManager.default.removeItem(atPath: lock)
        #expect(try f.plain(["config", "remote.origin.url"], in: f.repo) == "https://old.test.invalid/r.git")
    }
}

// MARK: - Fixture

/// Counts calls from any task.
private final class H6Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }

    var value: Int { lock.withLock { count } }
}

/// One value set from any task.
private final class H6Box<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    func set(_ value: Value) {
        lock.withLock { stored = value }
    }

    var value: Value { lock.withLock { stored } }
}

/// A throwaway agent root, a data root (whose staging folder the tests look at), and a stand-in `git` that answers
/// `git version`, logs `<pwd -P>` and its arguments for every other call, runs an optional action, then the real git.
/// Below `<tmp>/nucleic-tests-6h1-<uuid>`. Immutable, so a test can hand it to a task.
private final class H6Fixture: Sendable {
    let scratch: String
    let agent: String
    let dataRoot: URL
    let bin: String
    let log: String
    let action: String
    let realGit: String
    let repo: String

    var common: String { repo + "/.git" }
    var runner: GitRunner { GitRunner(executable: bin + "/git") }
    /// The staging folder in the file system's spelling (the scratch folder is already resolved).
    var stagingPath: String { dataRoot.path + "/host-git/staging" }

    init() throws {
        TestProcessGuards.install()
        let base = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-tests-6h1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: base, withIntermediateDirectories: true)
        scratch = H6Fixture.realPath(base)
        agent = scratch + "/agent"
        dataRoot = URL(fileURLWithPath: scratch + "/data", isDirectory: true)
        bin = scratch + "/bin"
        log = scratch + "/calls.log"
        action = scratch + "/action.sh"
        repo = agent + "/repo"
        for folder in [agent, dataRoot.path, bin] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        guard let found = H6Fixture.findRealGit() else {
            throw GitError.spawnFailed("git: not found on PATH (the stand-in needs a real git)")
        }
        realGit = found
        let script = """
            #!/bin/sh
            if [ "$#" -eq 1 ] && [ "$1" = "version" ]; then echo "git version 2.56.1"; exit 0; fi
            {
              echo "CALL"
              echo "CWD $(pwd -P)"
              for a in "$@"; do printf 'ARG %s\\n' "$a"; done
              echo "END"
            } >> '\(log)'
            if [ -f '\(action)' ]; then . '\(action)'; fi
            exec '\(realGit)' "$@"

            """
        try script.write(toFile: bin + "/git", atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin + "/git")
    }

    func cleanup() {
        try? FileManager.default.removeItem(atPath: scratch)
    }

    func trust(recorded: [String] = []) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: Set(recorded), agentWritableRoots: [agent], exemptCommonDirectories: [])
    }

    func scope<T: Sendable>(
        trust: HostGitTrustSnapshot? = nil, capture: HostGitLogCapture? = nil, _ body: () async throws -> T
    ) async throws -> T {
        try await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
                try await HostGitTrust.$override.withValue(trust ?? self.trust()) {
                    try await HostGitNotices.$testCapture.withValue(capture ?? HostGitLogCapture()) {
                        try await body()
                    }
                }
            }
        }
    }

    /// `case " $* " in *" <word> "*) <script> ;; esac` as the stand-in's action, before the real git.
    func setAction(_ word: String, _ script: String) throws {
        try "case \" $* \" in *\" \(word) \"*) \(script) ;; esac\n".write(toFile: action, atomically: true, encoding: .utf8)
    }

    /// A POSIX command printing `kib` KiB of NUL bytes on standard output (`dd` from `/dev/zero`).
    static func flood(kib: Int) -> String {
        "dd if=/dev/zero bs=1024 count=\(kib) 2>/dev/null"
    }

    /// The logged calls whose verb (the first argument after the global options) is `verb`, with all their arguments.
    func calls(verb: String) -> [[String]] {
        let text = (try? String(contentsOfFile: log, encoding: .utf8)) ?? ""
        var calls: [[String]] = []
        var current: [String]?
        for line in text.components(separatedBy: "\n") {
            if line == "CALL" {
                current = []
            } else if line == "END", let call = current {
                calls.append(call)
                current = nil
            } else if line.hasPrefix("ARG ") {
                current?.append(String(line.dropFirst(4)))
            }
        }
        let withValue: Set<String> = ["-c", "-C", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--config-env"]
        return calls.filter { args in
            var index = 0
            while index < args.count {
                guard args[index].utf8.first == 0x2D else { return args[index] == verb }
                index += withValue.contains(args[index]) ? 2 : 1
            }
            return false
        }
    }

    /// The names in the staging folder (none when it does not exist).
    func stagingEntries() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: stagingPath)) ?? []).sorted()
    }

    /// A placeholder record named `file` in the staging folder (made when missing), in the runner's form.
    func writeRecord(_ file: String, parent: String, name: String, identity: SessionFileOpen.Identity) throws {
        try FileManager.default.createDirectory(atPath: stagingPath, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "parent": parent, "name": name,
            "device": NSNumber(value: identity.device), "inode": NSNumber(value: identity.inode),
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: URL(fileURLWithPath: stagingPath + "/" + file))
    }

    /// A repository with one commit outside the agent root (plain git): a clone source.
    func sourceRepository() throws -> String {
        let source = scratch + "/source repo"
        try FileManager.default.createDirectory(atPath: source, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: source)
        try "# source\n".write(toFile: source + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: source)
        try plain(
            ["-c", "user.name=s", "-c", "user.email=s@test.invalid", "-c", "commit.gpgsign=false", "commit", "-q",
             "-m", "one"], in: source)
        return source
    }

    /// `repo` inside the agent root, with one commit on `main` (plain git).
    func makeRepository() throws {
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try plain(["init", "-q", "-b", "main"], in: repo)
        try plain(["config", "user.name", "Runner Test"], in: repo)
        try plain(["config", "user.email", "runner@test.invalid"], in: repo)
        try plain(["config", "commit.gpgsign", "false"], in: repo)
        try "# repo\n".write(toFile: repo + "/README.md", atomically: true, encoding: .utf8)
        try plain(["add", "README.md"], in: repo)
        try plain(["commit", "-q", "-m", "initial"], in: repo)
    }

    /// Plain git (never the runner), its trimmed standard output; throws on a non-zero exit.
    @discardableResult
    func plain(_ args: [String], in cwd: String) throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: realGit)
        process.arguments = args
        process.currentDirectoryURL = URL(fileURLWithPath: cwd)
        process.environment = [
            "HOME": scratch, "PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin",
            "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
        ]
        let out = Pipe()
        let err = Pipe()
        process.standardOutput = out
        process.standardError = err
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw GitError.commandFailed(
                command: "git " + args.joined(separator: " "), status: process.terminationStatus,
                stderr: String(decoding: errData, as: UTF8.self))
        }
        return String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Runs `path` with `arguments` (output discarded), bounded at 60 s (then terminated); its exit status, or -1.
    static func tool(_ path: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return -1
        }
        let deadline = Date().addingTimeInterval(60)
        while process.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
            return -1
        }
        return process.terminationStatus
    }

    /// A chain `top/d/d/…` of `levels` folders below `base`, a file `f` in each, made through descriptors (two held at a
    /// time), so no path longer than one component is ever handed to the kernel.
    static func makeChain(in base: String, top: String, levels: Int) throws {
        func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var current = open(base, O_RDONLY | O_DIRECTORY)
        guard current >= 0 else { throw failure() }
        defer { _ = close(current) }
        var name = top
        for _ in 0..<levels {
            guard mkdirat(current, name, 0o755) == 0 else { throw failure() }
            let next = openat(current, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            guard next >= 0 else { throw failure() }
            _ = close(current)
            current = next
            let file = openat(current, "f", O_WRONLY | O_CREAT | O_EXCL, mode_t(0o644))
            guard file >= 0 else { throw failure() }
            _ = close(file)
            name = "d"
        }
    }

    /// Whether an entry exists at `path` (`lstat`: a link counts).
    static func exists(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0
    }

    /// Device and inode of `path` (`lstat`); nil when it cannot be taken.
    static func identity(_ path: String) -> SessionFileOpen.Identity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SessionFileOpen.Identity(info)
    }

    static func realPath(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    private static func findRealGit() -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        let entries = path.split(separator: ":").map(String.init) + ["/usr/bin", "/usr/local/bin", "/opt/homebrew/bin"]
        for entry in entries where entry.hasPrefix("/") {
            let candidate = entry + "/git"
            if FileManager.default.isExecutableFile(atPath: candidate) { return realPath(candidate) }
        }
        return nil
    }
}
#endif

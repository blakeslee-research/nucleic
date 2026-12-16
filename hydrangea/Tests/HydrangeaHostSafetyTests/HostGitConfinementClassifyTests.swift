import Foundation
import Synchronization
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety

/// `HostGitConfinement.classify` against F0-3 and F0-4's tables (the stderr lines measured under the confinement on
/// macOS 27.2, with the app's layout: project `P`, its `.git`, the profile folder `S`).
@Suite("HostGitConfinement classify")
struct HostGitConfinementClassifyTests {
    struct Row: CustomStringConvertible, Sendable {
        let name: String
        let status: Int32?
        let stderr: String
        let expected: HostGitConfinedOutcome
        var description: String { name }
    }

    static let layout = ConfinementLayout()
    static let git = "/Users/u/P/.git"
    static let profile = "/Users/u/Data/host-git/profiles/abc"
    static let inside = HostGitConfinedOutcome.refusedInsideLocation(halfDone: HostGitHalfDoneState(markers: []))

    static let rows: [Row] = [
        // F0-4: the forms with "Operation not permitted".
        Row(name: "commit at a reflog link", status: 128,
            stderr: "fatal: cannot update the ref 'refs/heads/chat1': unable to append to '\(git)/logs/refs/heads/chat1': Operation not permitted",
            expected: inside),
        Row(name: "merge at MERGE_MSG", status: 128,
            stderr: "fatal: could not open '\(git)/MERGE_MSG' for writing: Operation not permitted", expected: inside),
        Row(name: "merge at the index", status: 128,
            stderr: "fatal: \(git)/index: index file open failed: Operation not permitted", expected: inside),
        Row(name: "add at a lock", status: 128,
            stderr: "fatal: Unable to create '\(git)/index.lock': Operation not permitted", expected: inside),
        Row(name: "add, temporary file", status: 1,
            stderr: "error: unable to create temporary file: Operation not permitted", expected: inside),
        Row(name: "merge at AUTO_MERGE (exit 2, a ref name only)", status: 2,
            stderr: "error: update_ref failed for ref 'AUTO_MERGE': cannot update ref 'AUTO_MERGE': unable to resolve reference 'AUTO_MERGE': Operation not permitted",
            expected: inside),
        Row(name: "merge at a loose object (exit 2)", status: 2,
            stderr: "error: unable to open loose object 0123abcd: Operation not permitted", expected: inside),
        Row(name: "worktree add (exit 255)", status: 255,
            stderr: "fatal: cannot update the ref 'refs/heads/w2': unable to append to '\(git)/logs/refs/heads/w2': Operation not permitted",
            expected: inside),
        Row(name: "pack through the profile folder (S is the common directory git sees)", status: 128,
            stderr: "fatal: Unable to create temporary file '\(profile)/objects/pack/tmp_pack_XXXXXX': Operation not permitted\nfatal: fetch-pack: invalid index-pack output",
            expected: inside),
        Row(name: "folded spelling of the location", status: 128,
            stderr: "fatal: Unable to create '/users/u/p/.git/packed-refs.lock': Operation not permitted",
            expected: inside),
        // F0-4: the forms WITHOUT that text.
        Row(name: "fetch at refs/remotes (exit 255)", status: 255,
            stderr: "error: cannot lock ref 'refs/remotes/origin/rx': unable to create directory for \(git)/refs/remotes/origin/rx\nerror: some local refs could not be updated; No such file or directory",
            expected: inside),
        Row(name: "stash (exit 1, no path)", status: 1, stderr: "Cannot save the current status", expected: inside),
        Row(name: "signing key not readable (class G, misleading text)", status: 128,
            stderr: "error: Couldn't load public key /Users/u/.ssh/id.pub: No such file or directory?\nfatal: failed to write commit object",
            expected: .refusedElsewhere),
        Row(name: "working directory not readable", status: 128,
            stderr: "fatal: Unable to read current working directory: Operation not permitted", expected: .refusedElsewhere),
        Row(name: "a settings file outside", status: 255,
            stderr: "error: could not lock config file /Users/u/.gitconfig: Operation not permitted",
            expected: .refusedElsewhere),
        // Accepted losses.
        Row(name: "branch -D (exit 0, two lines)", status: 0,
            stderr: "error: could not lock config file \(profile)/config\nwarning: update of config-file failed",
            expected: .acceptedLoss(.branchConfigLock)),
        Row(name: "config write (exit 255): the same lock, any exit", status: 255,
            stderr: "error: could not lock config file \(profile)/config: Operation not permitted",
            expected: .acceptedLoss(.branchConfigLock)),
        Row(name: "a local remote outside every root", status: 128,
            stderr: "fatal: '/Users/u/Other/repo' does not appear to be a git repository\nfatal: Could not read from remote repository.",
            expected: .acceptedLoss(.localRemoteOutside)),
        Row(name: "a remote NAME that does not exist is an ordinary failure", status: 128,
            stderr: "fatal: 'origin' does not appear to be a git repository", expected: .clean),
        Row(name: "credential store (exit 0)", status: 0,
            stderr: "fatal: unable to get credential storage lock in 1000 ms: Operation not permitted",
            expected: .acceptedLoss(.credentialStoreOutside)),
        Row(name: "an alternate outside", status: 128,
            stderr: "error: object directory /Users/u/Other/objects does not exist; check .git/objects/info/alternates",
            expected: .acceptedLoss(.alternateOutside)),
        // Exit 0 is never a failure.
        Row(name: "rebase at ORIG_HEAD (exit 0)", status: 0,
            stderr: "error: update_ref failed for ref 'ORIG_HEAD': cannot update ref 'ORIG_HEAD': unable to resolve reference 'ORIG_HEAD': Operation not permitted",
            expected: .clean),
        Row(name: "a refusal inside with exit 0", status: 0,
            stderr: "fatal: Unable to create '\(git)/index.lock': Operation not permitted", expected: .clean),
        Row(name: "excludes warning (exit 0)", status: 0,
            stderr: "warning: unable to access '/Users/u/.config/git/ignore': Operation not permitted", expected: .clean),
        Row(name: "excludes warning with a failure", status: 1,
            stderr: "warning: unable to access '/Users/u/.config/git/ignore': Operation not permitted",
            expected: .refusedElsewhere),
        Row(name: "an ordinary failure", status: 1, stderr: "error: pathspec 'x' did not match any file(s) known to git",
            expected: .clean),
        Row(name: "clean", status: 0, stderr: "", expected: .clean),
        // Order: a refusal inside the location wins over a loss in the same stderr (names in messages are an agent's).
        Row(name: "inside wins over an accepted loss", status: 128,
            stderr: "error: could not lock config file \(profile)/config\nfatal: Unable to create '\(git)/index.lock': Operation not permitted",
            expected: inside),
        Row(name: "a call ended by a signal is a failure", status: nil,
            stderr: "fatal: Unable to create '\(git)/index.lock': Operation not permitted", expected: inside),
    ]

    static func plan() -> HostGitConfinementPlan {
        layout.plan(layout.request())!
    }

    @Test(arguments: rows)
    func theRefusalTable(row: Row) {
        let outcome = HostGitConfinementFileFacts.$testFileFacts.withValue(Self.layout.files.facts) {
            HostGitConfinement.classify(status: row.status, stderr: row.stderr, statusByte: nil, plan: Self.plan())
        }
        #expect(outcome == row.expected)
    }

    /// Fix round 1 (R1-H1, the supervisor's ask): `git worktree remove` of a work tree that is itself a writable root of the
    /// call (located in it, outside every policy root) fails at its last step under the root-entry rule (measured: exit
    /// 255, this one line, the work tree unregistered, its empty folder left). That is a refused write, not a link that
    /// led one out of the repository: `.refusedElsewhere` (logged; no quarantine), although the folder is the location's.
    /// A folder INSIDE the root that git could not delete is still read as inside (quarantine).
    @Test func aRefusedRemovalOfARootsOwnFolderDoesNotQuarantine() {
        let layout = ConfinementLayout()
        let tree = "/Users/u/Elsewhere"
        layout.files.add(folders: [tree])
        layout.files.add(file: tree + "/.git")
        let plan = HostGitConfinementFileFacts.$testFileFacts.withValue(layout.files.facts) {
            layout.plan(layout.request(workTree: tree, workingDirectory: tree))
        }
        guard let plan else {
            Issue.record("not confined")
            return
        }
        #expect(plan.value("RW1") == tree)
        let outcome = { (stderr: String) in
            HostGitConfinementFileFacts.$testFileFacts.withValue(layout.files.facts) {
                HostGitConfinement.classify(status: 255, stderr: stderr, statusByte: nil, plan: plan)
            }
        }
        #expect(outcome("error: failed to delete '\(tree)': Operation not permitted") == .refusedElsewhere)
        #expect(outcome("error: failed to delete '\(tree)/sub': Operation not permitted") == Self.inside)
        #expect(outcome("error: failed to delete '\(tree)': Operation not permitted\nfatal: Unable to create '\(tree)/.git/x.lock': Operation not permitted")
            == Self.inside)
    }

    @Test func aStatusByteWinsOverAnyStderr() {
        for byte: UInt8 in [64, 65, 71, 72] {
            let outcome = HostGitConfinement.classify(
                status: 0, stderr: "fatal: Unable to create '\(Self.git)/index.lock': Operation not permitted",
                statusByte: byte, plan: Self.plan())
            #expect(outcome == .helperFailed(byte))
        }
    }

    /// Changed in fix round 1 (review R1-M2; class T). It used to ASSERT the weakness: a refusal after 1 MiB of filler,
    /// or after 5000 lines of noise, read as `.clean`. Git prints its fatal line LAST, so the classifier now reads the head
    /// AND the tail (128 KiB and 2048 lines each): a late refusal is found; a refusal in the middle of a long stderr is
    /// not read, and then the call (failed, nothing decided) is on the safe side, never `.clean`.
    @Test func stderrIsBounded() {
        let refusal = "fatal: Unable to create '\(Self.git)/index.lock': Operation not permitted"
        let elsewhere = "error: could not lock config file /Users/u/.gitconfig: Operation not permitted"
        let filler = String(repeating: "x", count: 1 << 20)
        // A late refusal after 1 MiB: found in the tail.
        #expect(HostGitConfinement.classify(status: 128, stderr: filler + "\n" + refusal, statusByte: nil, plan: Self.plan())
            == Self.inside)
        // The reviewer's case: 2100 warnings, then the refusal (exit 128): found.
        let warnings = String(repeating: "warning: in the working copy of 'f', LF will be replaced by CRLF\n", count: 2100)
        #expect(HostGitConfinement.classify(status: 128, stderr: warnings + refusal, statusByte: nil, plan: Self.plan())
            == Self.inside)
        let manyLines = String(repeating: "noise\n", count: 5000) + refusal
        #expect(HostGitConfinement.classify(status: 128, stderr: manyLines, statusByte: nil, plan: Self.plan()) == Self.inside)
        // A refusal ELSEWHERE in the middle of 1 MiB is not read (the bound holds); nothing read decided, the call
        // failed: the safe side (inside, quarantine), not `.clean` and not "elsewhere".
        let half = String(repeating: "y", count: 1 << 19)
        let middle = half + "\n" + elsewhere + "\n" + half + "\nfatal: the last line"
        #expect(HostGitConfinement.classify(status: 128, stderr: middle, statusByte: nil, plan: Self.plan()) == Self.inside)
        // The same middle with exit 0 is never a failure.
        #expect(HostGitConfinement.classify(status: 0, stderr: middle, statusByte: nil, plan: Self.plan()) == .clean)
        // A deciding line in the head or tail decides as usual (here: elsewhere, at the start).
        #expect(HostGitConfinement.classify(
            status: 128, stderr: elsewhere + "\n" + filler, statusByte: nil, plan: Self.plan()) == .refusedElsewhere)
        // Nothing truncated: an ordinary failure stays `.clean`.
        #expect(HostGitConfinement.classify(
            status: 1, stderr: String(repeating: "noise\n", count: 100), statusByte: nil, plan: Self.plan()) == .clean)
        // The read is bounded: at most 2 x 2048 lines, at most 256 KiB.
        let read = HostGitConfinement.boundedLines(String(repeating: "line\n", count: 100_000))
        #expect(read.truncated && read.lines.count == 2 * HostGitConfinement.classifyLineLimit)
        #expect(read.lines.reduce(0) { $0 + $1.utf8.count } <= HostGitConfinement.classifyByteLimit)
        #expect(!HostGitConfinement.boundedLines("a\nb\n").truncated)
        // A quoted path is cut at 4096 bytes before it is compared.
        let long = "'/" + String(repeating: "a", count: 10_000) + "'"
        #expect(HostGitConfinementLine.absolutePaths(in: long).first?.utf8.count == 4096)
    }

    /// Fix round 1 (review R1-M1): names an agent chooses (a branch, a file) never turn a refusal into an accepted loss.
    /// The reviewer's three lines, names holding git's escaped newline, quotes, and every loss phrase; each is a refusal
    /// inside the location (quarantine). Controls: git's own loss lines still are losses.
    static let injectedRows: [Row] = [
        Row(name: "probe: branch refs/heads/info/alternates", status: 128,
            stderr: "fatal: cannot lock ref 'refs/heads/info/alternates': unable to create directory for .git/refs/heads/info/alternates",
            expected: inside),
        Row(name: "control: the same line for branch feature", status: 128,
            stderr: "fatal: cannot lock ref 'refs/heads/feature': unable to create directory for .git/refs/heads/feature",
            expected: inside),
        Row(name: "probe: a file named docs/alternate object notes.txt", status: 128,
            stderr: "error: unable to create file docs/alternate object notes.txt: Operation not permitted", expected: inside),
        Row(name: "probe: a file named unable to get credential storage lock.md", status: 1,
            stderr: "error: unable to create file unable to get credential storage lock.md: Operation not permitted",
            expected: inside),
        Row(name: "a name with git's escaped newline and a forged loss line", status: 128,
            stderr: "error: unable to create file \"a\\nerror: could not lock config file \(profile)/config\": Operation not permitted",
            expected: inside),
        Row(name: "a ref name holding a quote and the config phrase", status: 128,
            stderr: "fatal: cannot lock ref 'refs/heads/could-not-lock-config-file'x': unable to create directory for .git/refs/heads/x",
            expected: inside),
        Row(name: "a file named after the remote message", status: 128,
            stderr: "error: unable to create file x' does not appear to be a git repository: Operation not permitted",
            expected: inside),
        Row(name: "a file named after the alternates message", status: 128,
            stderr: "error: unable to create file check .git/objects/info/alternates: Operation not permitted",
            expected: inside),
        Row(name: "the config phrase mid-line, no errno text", status: 128,
            stderr: "fatal: something about could not lock config file \(profile)/config", expected: inside),
        Row(name: "an unknown wording of the credential loss (another errno): a refusal, not a loss", status: 128,
            stderr: "fatal: unable to get credential storage lock in 1000 ms: File exists", expected: inside),
        Row(name: "an unknown wording of the alternates loss", status: 128,
            stderr: "error: object directory /Users/u/Other/objects is missing; check .git/objects/info/alternates",
            expected: .refusedElsewhere),
        // Controls: git's own loss lines.
        Row(name: "control: git's credential line without the timeout (older git)", status: 0,
            stderr: "fatal: unable to get credential storage lock: Operation not permitted",
            expected: .acceptedLoss(.credentialStoreOutside)),
        Row(name: "control: the config lock of the profile, git's line", status: 0,
            stderr: "error: could not lock config file \(profile)/config", expected: .acceptedLoss(.branchConfigLock)),
        Row(name: "control: an alternate inside the location is no loss and no refusal", status: 128,
            stderr: "error: object directory \(git)/objects2 does not exist; check .git/objects/info/alternates",
            expected: .clean),
        Row(name: "control: a local remote inside the location is an ordinary failure", status: 128,
            stderr: "fatal: '\(git)/x' does not appear to be a git repository", expected: .clean),
    ]

    @Test(arguments: injectedRows)
    func aNameAnAgentChoseNeverMakesAnAcceptedLoss(row: Row) {
        let outcome = HostGitConfinementFileFacts.$testFileFacts.withValue(Self.layout.files.facts) {
            HostGitConfinement.classify(status: row.status, stderr: row.stderr, statusByte: nil, plan: Self.plan())
        }
        #expect(outcome == row.expected)
    }

    @Test func noPathReachesALogLine() {
        let lines = Mutex<[String]>([])
        HostGitConfinementLog.$testSink.withValue({ line in lines.withLock { $0.append(line) } }) {
            HostGitConfinementFileFacts.$testFileFacts.withValue(Self.layout.files.facts) {
                for row in Self.rows {
                    _ = HostGitConfinement.classify(
                        status: row.status, stderr: row.stderr, statusByte: nil, plan: Self.plan())
                }
                _ = HostGitConfinement.classify(status: 1, stderr: "", statusByte: 72, plan: Self.plan())
            }
        }
        let captured = lines.withLock { $0 }
        #expect(!captured.isEmpty)
        for line in captured {
            #expect(!line.contains("/"), "\(line)")
            #expect(line.hasPrefix("hostgit.confine.outcome "))
        }
    }

    @Test func theHalfDoneMarkersAreReadWithoutFollowingALink() throws {
        let base = try ConfinementTemporaryFolder()
        defer { base.remove() }
        let gitDirectory = base.path + "/git"
        let manager = FileManager.default
        try manager.createDirectory(atPath: gitDirectory + "/rebase-merge", withIntermediateDirectories: true)
        #expect(manager.createFile(atPath: gitDirectory + "/MERGE_HEAD", contents: Data("x".utf8)))
        // A marker that is a link (to a missing target) still counts: it is seen, never followed.
        try manager.createSymbolicLink(atPath: gitDirectory + "/sequencer", withDestinationPath: base.path + "/missing")
        let plan = HostGitConfinementPlan(
            profileClass: .local, values: Array(repeating: "/x", count: 43), locationSpellings: [gitDirectory],
            markerDirectory: gitDirectory, profileSpellings: ["/s"])
        let outcome = HostGitConfinement.classify(
            status: 128, stderr: "fatal: could not open '\(gitDirectory)/MERGE_MSG' for writing: Operation not permitted",
            statusByte: nil, plan: plan)
        #expect(outcome == .refusedInsideLocation(halfDone: HostGitHalfDoneState(markers: [
            .mergeHead, .rebaseMerge, .sequencer,
        ])))
        // No marker: an empty list (after a refused rebase, switch or fast-forward merge git leaves none).
        try manager.removeItem(atPath: gitDirectory + "/MERGE_HEAD")
        try manager.removeItem(atPath: gitDirectory + "/rebase-merge")
        try manager.removeItem(atPath: gitDirectory + "/sequencer")
        let none = HostGitConfinement.classify(
            status: 128, stderr: "fatal: Unable to create '\(gitDirectory)/index.lock': Operation not permitted",
            statusByte: nil, plan: plan)
        #expect(none == .refusedInsideLocation(halfDone: HostGitHalfDoneState(markers: [])))
    }

    @Test func absolutePathsOfALine() {
        #expect(HostGitConfinementLine.absolutePaths(in: "fatal: \(Self.git)/index: index file open failed: x")
            == ["\(Self.git)/index"])
        #expect(HostGitConfinementLine.absolutePaths(in: "a 'refs/heads/x' b '/p/q' c") == ["/p/q"])
        #expect(HostGitConfinementLine.absolutePaths(in: "error: Couldn't load public key /k/id.pub: No such file?")
            == ["/k/id.pub"])
        #expect(HostGitConfinementLine.absolutePaths(in: "no paths at all") == [])
    }
}

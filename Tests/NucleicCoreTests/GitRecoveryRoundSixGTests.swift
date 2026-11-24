// H3 landing 1, round 6g (W6, reviews RD6f-7 and RA6f-4): the recovery list and the launch.
// - an unreadable journal FOLDER no longer says that operations wait for it (the list has no action for a folder): its
//   text (M49a) gives the user's way out; an unreadable ENTRY keeps today's text, and an entry that changed after it
//   was listed says to restart (M49b) and offers nothing;
// - launch recovery sweeps the staging folders of set-ups that crashed (the one call after the trust snapshot).
// Temporary folders and a data root of the test's own only.
#if DEBUG && !os(Windows)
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

@MainActor
@Suite("H3 round 6g (W6): the recovery list and the launch sweep", .serialized, .isolatedContainerSettings)
struct GitRecoveryRoundSixGTests {
    /// A scratch common directory (`<scratch>/.git`-like folder, realpath'd) and its journal.
    private struct Scratch {
        let base: String
        let common: String
        let journal: GitOperationJournal

        init() throws {
            let path = NSTemporaryDirectory() + "nucleic-tests-6gw6-"
                + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
            try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            if let resolved = realpath(path, nil) {
                base = String(cString: resolved)
                free(resolved)
            } else {
                base = path
            }
            common = base + "/common"
            try FileManager.default.createDirectory(atPath: common, withIntermediateDirectories: true)
            journal = GitOperationJournal(commonDir: common)
        }

        func remove() { try? FileManager.default.removeItem(atPath: base) }

        func makeJournalFolder() throws {
            try FileManager.default.createDirectory(atPath: journal.directory, withIntermediateDirectories: true)
        }

        /// The journal folder replaced by a plain file, so it cannot be opened as a folder.
        func makeJournalFolderAFile() throws {
            try Data("not a folder".utf8).write(to: URL(fileURLWithPath: journal.directory))
        }

        func entry(_ name: String) -> String { (journal.directory as NSString).appendingPathComponent(name) }
    }

    // MARK: M49a — the journal folder

    /// RD6f-7's proof. The journal folder is a file: the reconciler reports it unreadable by the folder's own path, and the
    /// scanner's item gives the user's way out (M49a, with the reason escaped as the entry text escapes it) instead of
    /// claiming that operations wait for it; Discard is never offered for it, and `offerDiscard` leaves the text alone.
    /// Fails with the old `.unreadable` arm of `GitRecoveryScanner.item(for:repository:)` (`AppStore+GitRecovery.swift`,
    /// the one `summary:` text "A Git operation journal could not be read …" for every path): the item then says
    /// "operations on this repository wait until it is resolved".
    @Test(.hostGitTestTrust) func anUnreadableJournalFolderSaysWhatToDo() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeJournalFolderAFile()

        // The real settlement path: the folder cannot be opened, so the whole journal is reported by its path.
        let settlements = await GitOperationReconciler(git: GitRunner()).reconcileAll(in: scratch.journal)
        let settlement = try #require(settlements.first)
        #expect(settlements.count == 1)
        guard case .unreadable(let path, let reason) = settlement else {
            Issue.record("the journal folder as a file is not reported as unreadable")
            return
        }
        #expect(HostPathBytes.same(path, scratch.journal.directory))

        var item = try #require(GitRecoveryScanner.item(for: settlement, repository: scratch.common))
        #expect(item.kind == .journalUnreadable && item.id == scratch.journal.directory)
        let expected = HostGitRecoveryTexts.journalFolderUnreadable(reason: GitRecoveryText.escaped(reason, limit: 160))
        #expect(item.summary == expected)
        // It names the way out, and no longer says that operations wait until the list resolves something.
        #expect(item.summary.contains("nucleic-operations") && item.summary.contains("restart Nucleic"))
        #expect(!item.summary.contains("wait until it is resolved"))

        // No store action acts on a folder: nothing is offered, and the text is kept.
        GitRecoveryText.offerDiscard(&item, journal: scratch.journal)
        #expect(item.discardAction == nil && item.discardListed == nil)
        #expect(item.summary == expected)

        // The same item for a reason that carries a control character and a very long text stays one escaped line.
        let hostile = "bad\u{1B}[31m" + String(repeating: "x", count: 400)
        let hostileItem = try #require(GitRecoveryScanner.item(
            for: .unreadable(path: scratch.journal.directory, reason: hostile), repository: scratch.common))
        #expect(hostileItem.summary == HostGitRecoveryTexts.journalFolderUnreadable(
            reason: GitRecoveryText.escaped(hostile, limit: 160)))
        #expect(!hostileItem.summary.contains("\u{1B}"))
    }

    /// An unreadable ENTRY (a path inside the journal folder) keeps today's text: it does hold operations up, and
    /// `offerDiscard` gives it Discard. Guards the other direction of the fix (the folder test above fails without the
    /// fix; this one fails when the arm gives every unreadable item the folder's text).
    @Test(.hostGitTestTrust) func anUnreadableEntryKeepsItsOwnTextAndGetsDiscard() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeJournalFolder()
        let path = scratch.entry("gop-6gw6-entry.json")
        try Data("{ not a record".utf8).write(to: URL(fileURLWithPath: path))

        var item = try #require(GitRecoveryScanner.item(
            for: .unreadable(path: path, reason: "not decodable"), repository: scratch.common))
        #expect(item.summary.contains("operations on this repository wait until it is resolved"))
        #expect(item.summary != HostGitRecoveryTexts.journalFolderUnreadable(reason: "not decodable"))

        GitRecoveryText.offerDiscard(&item, journal: scratch.journal)
        #expect(item.discardAction == HostGitRecoveryTexts.discardAction && item.discardListed != nil)
        #expect(item.summary == HostGitRecoveryTexts.rejectedRecord(subject: HostGitRefusal.thisRepository))
    }

    // MARK: M49b — an entry that changed

    /// RD6f-7's second proof. An entry listed as unreadable is gone (removed, or replaced by something no entry) by the
    /// time `offerDiscard` identifies it: it offers no action and its summary says to restart (M49b), where it used to
    /// keep "operations on this repository wait until it is resolved" with no button. Fails with the `item.summary =
    /// HostGitRecoveryTexts.journalEntryChanged` line removed from `offerDiscard` (`AppStore+GitRecovery.swift`).
    @Test(.hostGitTestTrust) func anEntryThatChangedSaysRestart() throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        try scratch.makeJournalFolder()
        let path = scratch.entry("gop-6gw6-changed.json")
        try Data("{ not a record".utf8).write(to: URL(fileURLWithPath: path))
        // Listed: identifiable now.
        #expect(scratch.journal.listedIdentity(ofEntryAt: path) != nil)
        var item = try #require(GitRecoveryScanner.item(
            for: .unreadable(path: path, reason: "not decodable"), repository: scratch.common))

        // Then it changes: the file is removed before the list offers anything.
        try FileManager.default.removeItem(atPath: path)
        #expect(scratch.journal.listedIdentity(ofEntryAt: path) == nil)

        GitRecoveryText.offerDiscard(&item, journal: scratch.journal)
        #expect(item.summary == HostGitRecoveryTexts.journalEntryChanged)
        #expect(item.discardAction == nil && item.discardListed == nil)
        #expect(item.kind == .journalUnreadable)
        // It stays a plain, listed item with its own way out: the text says to restart.
        #expect(item.summary.contains("Restart Nucleic"))
    }

    // MARK: RA6f-4 — the launch sweep

    /// RA6f-4's proof. Launch recovery sweeps the staging folders of set-ups that crashed: a call folder `<pid>-…` of a
    /// process that is gone is removed, this process's own stays. The data root is the test's own (`testDataRoot`), so
    /// nothing real is touched. Fails with the call to `GitRunner.sweepStagingAtLaunch(trust:)` removed from
    /// `recoverInterruptedGitOperations` (`AppStore+GitRecovery.swift`, right after `HostGitTrust.merge`): the stale
    /// folder is still there afterwards. (Needs W1's body of the sweep, which integration compiles with this file.)
    @Test(.hostGitTestTrust) func launchRecoverySweepsStagingFoldersOfDeadProcesses() async throws {
        let scratch = try Scratch()
        defer { scratch.remove() }
        let dataRoot = URL(fileURLWithPath: scratch.base + "/data", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        // The staging folder as the runner opens it: `<realpath(data root)>/host-git/staging`, 0700.
        let staging = scratch.base + "/data/host-git/staging"
        try FileManager.default.createDirectory(
            atPath: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        // A pid that is certainly gone: a child that ran and was reaped.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        child.waitUntilExit()
        let deadPid = child.processIdentifier
        let stale = staging + "/\(deadPid)-6GW6-STALE"
        let own = staging + "/\(getpid())-6GW6-OWN"
        for folder in [stale, own] {
            try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: URL(fileURLWithPath: folder + "/marker"))
        }

        try await NucleicPaths.$testDataRoot.withValue(dataRoot) {
            let store = AppStore(
                database: try GRDBMetadataStore(path: nil), worktrees: GitWorktreeManager(),
                transcriptsDir: URL(fileURLWithPath: scratch.base + "/transcripts", isDirectory: true)
            ) { _ in ScriptedBackend { _, _ in } }
            await store.recoverInterruptedGitOperations()
        }

        var info = stat()
        #expect(lstat(stale, &info) != 0, "the staging folder of a process that is gone was not swept at launch")
        #expect(lstat(own, &info) == 0, "this process's own staging folder must stay")
    }
}
#endif

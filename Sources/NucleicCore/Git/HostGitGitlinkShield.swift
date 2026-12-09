import Foundation

/// Lets the app merge in a repository that has submodules, without git ever starting a second git inside one.
///
/// A `merge` that is not a fast-forward runs `git stash create` first; when the tree has a tracked change that starts
/// `git status` inside every populated submodule whose gitlink the index holds, under that submodule's own settings
/// (its filters, which an agent can set), on this Mac. The runner's merge gate therefore refused every such merge, and
/// with it every autoship of a project with a submodule (the squash into the target, the merge of the target back into
/// the chat's branch).
///
/// What stops that structurally is the entry's `skip-worktree` bit: git never compares the work tree with an entry that
/// carries it (`git stash create` itself passes `--ignore-skip-worktree-entries` to the `update-index` it starts; measured
/// with git 2.47.3: a dirty tree, a stat-dirty submodule and a clean filter in the submodule's own config start no
/// child). A pin by name cannot do it: a gitlink with no `.gitmodules` entry has no name to pin.
///
/// The bit is set on the app's checked copy of the index (`HostGitStaging.withCheckedIndex`), which only the app writes
/// and which lies outside every agent-writable root, for the length of the merge, and cleared again before the copy is
/// written back, so the repository's own index never keeps it. The merge gate (`GitRunner.submoduleIndexGate`) reads
/// the copy and admits a merge only when every gitlink in it carries the bit, so a caller that does not shield is still
/// refused as before.
extension GitRunner {
    /// Runs `body` with every gitlink entry of the checked copy `indexPath` marked `skip-worktree`, then clears the
    /// marks this call set (a mark the entry already had, the user's own, stays). `cwd` is the work tree's top.
    ///
    /// A failure to mark throws before `body` runs. A failure to clear after a `body` that succeeded throws too: the
    /// caller then treats the merge as failed (and rolls it back) instead of leaving a mark in the user's index. When
    /// `body` throws, the clear is best effort and `body`'s error is the one thrown.
    ///
    /// Stated limit: a gitlink the merge left conflicted (stages 1 to 3) cannot be cleared by `update-index`; the mark
    /// stays on it until the abort that follows a conflicted merge (`reset --merge`) replaces the entry.
    func withGitlinksShielded<T: Sendable>(
        in cwd: String, indexPath: String, _ body: @Sendable () async throws -> T
    ) async throws -> T {
        let env = ["GIT_INDEX_FILE": indexPath]
        let marked = try await markGitlinks(in: cwd, env: env)
        let result: T
        do {
            result = try await body()
        } catch {
            if !marked.isEmpty { _ = try? await clearGitlinks(marked, in: cwd, env: env) }
            throw error
        }
        if !marked.isEmpty { try await clearGitlinks(marked, in: cwd, env: env) }
        return result
    }

    /// One record of `ls-files -v -s -z`: `<tag> <mode> <id> <stage>\t<path>`. Only the gitlinks are returned.
    private struct GitlinkRecord {
        let name: String
        let stage: Int
        /// The tag is `S` (or `s`, with the assume-unchanged bit): the entry has `skip-worktree`.
        let skipWorktree: Bool
    }

    private func gitlinkRecords(in cwd: String, env: [String: String]) async throws -> [GitlinkRecord] {
        let listing = try await run(["ls-files", "-v", "-s", "-z"], in: cwd, env: env)
        guard listing.ok else {
            throw GitError.commandFailed(command: "git ls-files -v -s", status: listing.status, stderr: listing.stderr)
        }
        var records: [GitlinkRecord] = []
        for record in HostPathBytes.splitAtNUL(listing.stdout.utf8) {
            guard let tab = record.firstIndex(of: 0x09) else { continue }
            let fields = record[record.startIndex..<tab].split(separator: 0x20, omittingEmptySubsequences: true)
            guard fields.count == 4, fields[1].elementsEqual(Array("160000".utf8)), let tag = fields[0].first else {
                continue
            }
            let name = String(decoding: record[(tab + 1)...], as: UTF8.self)
            // A name git printed with bytes that are not UTF-8 would no longer match once decoded.
            guard !name.contains("\u{FFFD}") else {
                throw GitError.commandFailed(
                    command: "git ls-files -v -s", status: 128, stderr: "fatal: a submodule entry's name is not UTF-8.\n")
            }
            records.append(GitlinkRecord(
                name: name, stage: Int(String(decoding: fields[3], as: UTF8.self)) ?? -1,
                skipWorktree: tag == 0x53 || tag == 0x73))
        }
        return records
    }

    /// Marks the merged (stage 0) gitlinks that are not marked yet; the names it marked.
    private func markGitlinks(in cwd: String, env: [String: String]) async throws -> [String] {
        // A conflicted gitlink (stages 1 to 3) is left alone: `update-index` cannot mark it, and the gate refuses it.
        let todo = try await gitlinkRecords(in: cwd, env: env)
            .filter { $0.stage == 0 && !$0.skipWorktree }
            .map(\.name)
        guard !todo.isEmpty else { return [] }
        try await checkedSpliced(["update-index", "--skip-worktree", "--"], todo, in: cwd, env: env)
        return todo
    }

    /// Clears the mark from the entries of `marked` that are still merged gitlinks with the mark (the merge may have
    /// removed, replaced or conflicted one).
    private func clearGitlinks(_ marked: [String], in cwd: String, env: [String: String]) async throws {
        let wanted = Set(marked.map { Array($0.utf8) })
        let todo = try await gitlinkRecords(in: cwd, env: env)
            .filter { $0.stage == 0 && $0.skipWorktree && wanted.contains(Array($0.name.utf8)) }
            .map(\.name)
        guard !todo.isEmpty else { return }
        try await checkedSpliced(["update-index", "--no-skip-worktree", "--"], todo, in: cwd, env: env)
    }
}

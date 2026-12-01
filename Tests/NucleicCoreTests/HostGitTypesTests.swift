import Foundation
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// Part A of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.2, 3.4, 3.6.6, 3.10, 4.1 and 5.3 A).
// The first suite reaches no other part's code and runs as soon as it compiles. The second suite reaches the snapshot's
// LOG2 line (`HostGitNotices.repositoryHash` and `HostGitNotices.log`, part C) and runs only after part C is written.

@Suite("Host git types")
struct HostGitTypesTests {
    // MARK: Versions and hook policy (section 3.4, H3-D54)

    @Test func versionParsesAppleHomebrewWindowsAndLinux() {
        #expect(HostGitVersion.parse("git version 2.39.5 (Apple Git-154)\n") == version(2, 39, 5))
        #expect(HostGitVersion.parse("git version 2.56.1\n") == version(2, 56, 1))
        #expect(HostGitVersion.parse("git version 2.47.1.windows.1") == version(2, 47, 1))
        #expect(HostGitVersion.parse("git version 2.43.0") == version(2, 43, 0))
        #expect(HostGitVersion.parse("  git version 2.53.0-rc0  ") == version(2, 53, 0))

        let garbage = [
            "", "\n", "hello", "git version", "git version ", "git version x.y.z", "version 2.39.5",
            "git version 2", "git version 2..5", "git  version 2.39.5", "GIT VERSION 2.39.5", "git version -2.39.5",
        ]
        for output in garbage {
            #expect(HostGitVersion.parse(output) == nil, "\(output.debugDescription) parsed")
        }

        #expect(version(2, 39, 5).description == "2.39.5")
        #expect(HostGitVersion.ceiling.description == "2.56.x")
    }

    @Test func hookPolicyByVersion() {
        #expect(HostGitHookPolicy.forVersion(version(2, 39, 5)) == HostGitHookPolicy.none)
        #expect(HostGitHookPolicy.forVersion(version(2, 53, 0)) == HostGitHookPolicy.none)
        #expect(HostGitHookPolicy.forVersion(version(2, 53, 9)) == HostGitHookPolicy.none)
        #expect(HostGitHookPolicy.forVersion(version(2, 54, 0)) == .perNameOnly)
        #expect(HostGitHookPolicy.forVersion(version(2, 54, 3)) == .perNameOnly)
        #expect(HostGitHookPolicy.forVersion(version(2, 55, 0)) == .pinEventSwitches)
        #expect(HostGitHookPolicy.forVersion(version(2, 57, 0)) == .pinEventSwitches)
        #expect(HostGitHookPolicy.forVersion(nil) == .pinEventSwitches)
        // Nothing is refused by version: the policy has these three outcomes and no other (LOG1's `hooks=` values).
        #expect(HostGitHookPolicy.allCases.map(\.rawValue) == ["none", "per-name", "pinned"])
        #expect(HostGitExecutable(path: "/usr/bin/git", version: nil).hookPolicy == .pinEventSwitches)
        #expect(HostGitExecutable(path: "/usr/bin/git", version: version(2, 54, 3)).hookPolicy == .perNameOnly)
    }

    @Test func ceilingComparesMinorOnly() {
        #expect(!executable(version(2, 56, 0)).isAboveCeiling)
        #expect(!executable(version(2, 56, 9)).isAboveCeiling)
        #expect(!executable(version(2, 56, 1000)).isAboveCeiling)
        #expect(!executable(version(2, 39, 5)).isAboveCeiling)
        #expect(executable(version(2, 57, 0)).isAboveCeiling)
        #expect(executable(version(3, 0, 0)).isAboveCeiling)
        #expect(!executable(nil).isAboveCeiling)
        #expect(version(2, 56, 9) < HostGitVersion.ceiling)
        #expect(version(2, 57, 0) > HostGitVersion.ceiling)
        #expect(version(2, 9, 9) < version(2, 10, 0))
    }

    @Test func executableKindByResolvedName() {
        #expect(HostGitExecutableKind.of(resolvedPath: "/usr/bin/git") == .git)
        #expect(HostGitExecutableKind.of(resolvedPath: "/opt/homebrew/bin/gh") == .gh)
        #expect(HostGitExecutableKind.of(resolvedPath: #"C:\Program Files\Git\cmd\git.exe"#) == .git)
        #expect(HostGitExecutableKind.of(resolvedPath: #"C:\Tools\GH.EXE"#) == .gh)
        #expect(HostGitExecutableKind.of(resolvedPath: "/usr/bin/git-lfs") == .passThrough)
        #expect(HostGitExecutableKind.of(resolvedPath: "/tmp/fake-git") == .passThrough)
        #expect(HostGitExecutableKind.of(resolvedPath: "/usr/bin/git/") == .git)
        #expect(HostGitExecutableKind.of(resolvedPath: "") == .passThrough)
    }

    // MARK: Spawn policy (section 3.7, seam S3)

    @Test func spawnPolicyTaskLocalAndDebugOverride() async {
        #expect(HostGitSpawnPolicy.effective == .standard)

        // Two concurrent tasks, one inside the scope and one outside, see different policies.
        await withTaskGroup(of: (Bool, HostGitSpawnPolicy).self) { group in
            group.addTask {
                await HostGitSpawnPolicy.$current.withValue(.allowingLocalClone) { () async -> (Bool, HostGitSpawnPolicy) in
                    await Task.yield()
                    return (true, HostGitSpawnPolicy.effective)
                }
            }
            group.addTask { () async -> (Bool, HostGitSpawnPolicy) in
                await Task.yield()
                return (false, HostGitSpawnPolicy.effective)
            }
            for await (inside, policy) in group {
                #expect(policy == (inside ? HostGitSpawnPolicy.allowingLocalClone : .standard))
            }
        }

        #if DEBUG
        let overridden: HostGitSpawnPolicy = await HostGitSpawnPolicy.$testOverride.withValue(.allowingLocalClone) {
            () async -> HostGitSpawnPolicy in
            await Task.yield()
            return HostGitSpawnPolicy.effective
        }
        #expect(overridden == .allowingLocalClone)
        // The override wins over `current` when set.
        let both: HostGitSpawnPolicy = await HostGitSpawnPolicy.$current.withValue(.allowingLocalClone) {
            () async -> HostGitSpawnPolicy in
            await HostGitSpawnPolicy.$testOverride.withValue(.standard) { () async -> HostGitSpawnPolicy in
                await Task.yield()
                return HostGitSpawnPolicy.effective
            }
        }
        #expect(both == .standard)
        #endif
        #expect(HostGitSpawnPolicy.effective == .standard)
    }

    // MARK: Values

    @Test func keyValueKeepsValuelessDistinctFromEmpty() {
        let valueless = HostGitKeyValue(key: "rerere.enabled", value: nil)
        let empty = HostGitKeyValue(key: "rerere.enabled", value: "")
        #expect(valueless != empty)
        #expect(valueless.value == nil)
        #expect(empty.value == "")
        #expect(HostGitConfigChange(key: "rerere.enabled", values: [nil]) != HostGitConfigChange(key: "rerere.enabled", values: [""]))
        #expect(HostGitConfigChange(key: "rerere.enabled", values: [nil]) != HostGitConfigChange(key: "rerere.enabled", values: []))
        #expect(HostGitConfigChange(key: "rerere.enabled", values: [nil, "VALUE-MARKER-1"]).values == [nil, "VALUE-MARKER-1"])
    }

    // MARK: Refusal texts (section 3.10's table, H3-D119, H3-D122)

    @Test func refusalTextsNameNoPathHashOrValue() {
        let hash = "0badc0de"
        let hostileFlag = "--shallow-since=/Users/VALUE-MARKER-1/secret\nrm"
        let hostileArgument = "worktree prune /tmp/VALUE-MARKER-2\n--force"
        // Round 6h (H3-D159, replacing H3-D142): no command for the user; a git command only for the chat's agent, right
        // after `lead` and followed by `reason`. M50 is deleted.
        let lead = "to run this in its sandbox: "
        // Round 6i (class T): M67, and M3's route in the project's own folder without "Otherwise check …" (T6h-8, T6h-14).
        let reason = " The agent runs it inside the project's sandbox, not with your rights, so the repository's settings "
            + "and hooks can't start programs on your Mac; what it changes in the repository changes the project's folder "
            + "on your Mac too."
        // Round 6j (class T, M3''): the repair finds a moved project folder or a changed pointer, not a moved chat folder.
        let m3Tail = ", so its git settings could come from somewhere else. If you moved the project's folder yourself, or "
            + "the chat's `.git` file was changed, ask the agent of one of this project's chats, working in the project's "
            + "own folder, \(lead)`git worktree repair`.\(reason) If you moved or renamed the chat's own folder, move it "
            + "back where it was: that repair doesn't find a chat folder that moved."
        let m11 = "Nucleic paused git in this repository: it couldn't prepare the private copy of git settings it runs "
            + "git with, so it didn't run git there ("

        var cases: [(HostGitRefusal, String)] = []
        cases.append((.location(.pointerMismatch, repositoryHash: hash),
             "Nucleic stopped running git in this repository: the worktree's git pointer does not name the project's own git folder" + m3Tail))
        cases.append((.location(.pointerMismatch, repositoryHash: nil),
             "Nucleic stopped running git in this repository: the worktree's git pointer does not name the project's own git folder" + m3Tail))
        // Round 6d: M3 for a `.git` of the wrong kind no longer recommends `git worktree repair`.
        cases.append((.location(.gitEntryNotRegular, repositoryHash: hash),
             "Nucleic stopped running git in this repository: the worktree's .git is neither a regular file nor a folder, "
                + "so its git settings could come from somewhere else. If you made it yourself, replace it with the `.git` "
                + "file or folder git made; otherwise ask the agent of one of this project's chats what put it there."))
        // Round 6d (T1, R6-4): M3's variant covers a link or a file git doesn't write; the other causes have their own.
        cases.append((.location(.linkBelowRoot, repositoryHash: hash),
             "Nucleic stopped running git in this repository: its git folder holds a link, or a file of a kind or name "
                + "git doesn't write there, which Nucleic doesn't accept in a repository agents can change. Nucleic runs "
                + "no git there until it is removed: if you made it yourself, replace it with a real folder or file; "
                + "otherwise ask the agent of one of this project's chats what put it there."))
        // M23 (T1).
        cases.append((.location(.sharedObjectStore, repositoryHash: hash),
             "Nucleic stopped running git in this repository: it borrows its objects from another repository (a shared "
                + "object store, for example after a clone with `--shared` or `--reference`), which Nucleic doesn't "
                + "accept in a repository agents can change. If you made it that way yourself, add a fresh clone made "
                + "without those options as the project instead. Or ask the agent of one of this project's chats "
                + "\(lead)`git repack -a -d`, and then, only if that succeeded, to delete the `alternates` file in the "
                + "`info` folder of the `objects` folder inside `.git`; this works only when the other repository lies "
                + "inside the project."
                + "\(reason) Then try again."))
        // M24 (T1; round 6h: the agent's route).
        cases.append((.location(.tooManyRefs, repositoryHash: hash),
             "Nucleic didn't run git in this repository: it has more loose refs and reflog files than Nucleic checks "
                + "before updating refs (50,000 in all). Ask the agent of one of this project's chats "
                + "\(lead)`git pack-refs --all`. If that is not enough, ask it also to expire old reflog entries, which "
                + "shortens how far back the reflog can undo changes.\(reason) Then try again."))
        // M25 (T1, R6-9; round 6h: the agent's route).
        cases.append((.location(.tooManyPacks, repositoryHash: hash),
             "Nucleic didn't run git in this repository: its pack folder holds more files than Nucleic checks (10,000). "
                + "Ask the agent of one of this project's chats \(lead)`git repack -a -d`, which combines the packs."
                + "\(reason) Then try again."))
        // M15 (rule 1; round 6h: the agent's route).
        cases.append((.location(.reftable, repositoryHash: hash),
             "Nucleic doesn't run git in this repository yet: it stores its refs in the reftable format, which this "
                + "version of Nucleic doesn't support in a repository agents can change. To use it with Nucleic now, ask "
                + "the agent of one of this project's chats \(lead)`git refs migrate --ref-format=files` (it needs git "
                + "2.46 or newer there).\(reason) Support for reftable will return in a later version."))
        // M21 (rule 5; round 6h: the agent's route).
        cases.append((.location(.symbolicBranch, repositoryHash: hash),
             "Nucleic didn't run git in this repository: the checked-out branch is an alias of another branch (a symbolic "
                + "ref, for example `master` pointing at `main`), which Nucleic doesn't follow in a repository agents can "
                + "change. Ask the agent of one of this project's chats \(lead)`git symbolic-ref HEAD refs/heads/`, "
                + "followed by the name of the branch the alias names; that changes no file.\(reason) Then try again."))
        // M22 (T2; round 6h, Z6g-12: no folder moved).
        cases.append((.location(.separateGitDirectory, repositoryHash: hash),
             "Nucleic doesn't run git in this repository: its `.git` is a file that points at a git folder somewhere else "
                + "(a separate git directory, or a submodule of another repository). In a project agents can change, "
                + "Nucleic only runs git where `.git` is the project's own folder, and agents can rewrite that file to "
                + "point at any folder. If you set the project up this way yourself, add the repository that owns that git "
                + "folder as the project instead. If you didn't, don't move or add the folder the file names: it may not "
                + "belong to this project; ask the agent of one of this project's chats to put the project's own git "
                + "folder back."))   // round 6j (class T): M22', no "in its sandbox"
        // M34 (round 6e, review A2, A2-4c; round 6h: the agent's route).
        cases.append((.location(.lfsStoreTooLarge, repositoryHash: hash),
             "Nucleic didn't run git in this repository: its Git LFS store (the `lfs` folder inside `.git`) holds more "
                + "files and folders than Nucleic checks (200,000) before it lets git start Git LFS in a repository agents "
                + "can change. Ask the agent of one of this project's chats \(lead)`git lfs prune`, which deletes the "
                + "local copies of Git LFS files that are already pushed and no longer checked out (it needs Git LFS in "
                + "the sandbox).\(reason) Then try again."))
        // M37 (round 6f, review RA, S3-2). Round 6k (class T, H3-D220; RJ1-4): M37'.
        cases.append((.location(.unreadableState, repositoryHash: hash),
             "Nucleic didn't run git in this repository: a file in the repository's git folder that Nucleic checks "
                + "before running git couldn't be read, or is much larger than git makes it in normal use. Nucleic runs "
                + "no git there until that changes. In Finder, open the project's folder, press Shift-Command-Period to "
                + "show hidden items, and open the `.git` folder: check with Get Info that you can read it and the files "
                + "in it, and look for a very large file, such as `FETCH_HEAD`, a file in `logs`, or one in "
                + "`rebase-merge`, `rebase-apply` or `sequencer`. `FETCH_HEAD` can be deleted (git writes it again at the "
                + "next fetch); for any other file, ask the agent of one of this project's chats to remove it. Then try "
                + "again."))
        // M38 (round 6f, RB-11; round 6g: `readTimedOut`, one cause).
        cases.append((.location(.readTimedOut, repositoryHash: hash),
             "Nucleic stopped a git read in this repository: git didn't answer within 30 seconds, and in a repository "
                + "agents can change Nucleic doesn't wait longer. A setting in the repository's git config may be the cause "
                + "(for example an include of a file that never finishes reading), or the disk was slow. Look at the "
                + "`config` file in the repository's `.git` folder with a text editor, then try again."))
        // M8, corrected (T3).
        cases.append((.location(.unsupportedLayout, repositoryHash: hash),
             "Nucleic didn't run git in this repository: the project folder is a linked worktree or a submodule checkout, "
                + "or lies inside another repository, and Nucleic treats it as a folder agents can change (its sandbox is "
                + "on, or its settings were once saved with a sandbox setting). Nucleic can't check where its git settings "
                + "come from, so it doesn't run git in it. Add the main repository's own folder as the project instead."))
        cases.append((.location(.noRepository, repositoryHash: nil),
             "Nucleic didn't run git: no repository was found where one is expected, and the folder lies inside a "
                + "sandboxed folder, so Nucleic doesn't look further up. Check that the project folder still holds its "
                + "repository."))
        cases.append((.gitLFSMissing,
             "Nucleic didn't push: this repository uses Git LFS, and Nucleic couldn't use git-lfs for it (git-lfs isn't "
                + "installed on this Mac, or the repository's Git LFS server is a folder on this Mac, which Nucleic doesn't "
                + "contact). Pushing without it would leave the remote with files missing their content. Install git-lfs "
                + "on this Mac, outside the folders agents work in, and try again; if the Git LFS server is a folder on "
                + "this Mac, give the repository a Git LFS server with an https or ssh address."))
        cases.append((.quarantined(repositoryHash: hash),
             "Nucleic has stopped running git in this repository until you restart Nucleic: its git settings changed "
                + "while Nucleic was running git, which is what an attempt to slip a program past Nucleic's checks looks "
                + "like. Ask the agent of one of this project's chats to show you the repository's git settings, then "
                + "restart Nucleic."))
        cases.append((.profileUnavailable(.dataRootExposed, repositoryHash: hash),
             m11 + "Nucleic's data folder is inside a sandboxed folder)."))
        cases.append((.profileUnavailable(.unreadableConfig, repositoryHash: hash),
             m11 + "the repository's git settings couldn't be read)."))
        cases.append((.profileUnavailable(.unknownExtension, repositoryHash: hash),
             m11 + "the repository uses a git extension this version of Nucleic doesn't support)."))
        // Round 6d (T5): `buildFailed` covers more than a full disk; the busy lock has its own reason (M26).
        cases.append((.profileUnavailable(.buildFailed, repositoryHash: hash),
             m11 + "the copy couldn't be written or checked; the disk may be full, or the repository's git folder changed "
                + "while Nucleic was reading it)."))
        cases.append((.profileUnavailable(.repositoryBusy, repositoryHash: hash),
             m11 + "another git call of Nucleic was working in this repository (in this copy of Nucleic or in another "
                + "one, such as a release, canary or development build) and didn't finish while Nucleic waited for it)."))
        // M27 (T4).
        cases.append((.profileUnavailable(.usersExcludesInsideRoot, repositoryHash: hash),
             "Nucleic didn't commit in this repository: the list of ignored files (or file attributes) your git uses, "
                + "named in your global git config or git's default file in your `.config` folder, lies inside a folder "
                + "agents can change, so an agent could make Nucleic commit files you meant to keep out. This stops commits "
                + "in every project. Move that file out of the project folder and point `core.excludesFile` (or "
                + "`core.attributesFile`) at its new place. Change counts keep updating."))
        // M35 (round 6e, review A2, A2-7): the user's own value in a form Nucleic can't place stops staging, with the
        // setting named, instead of a silent empty file.
        let m35Forms = "in a form Nucleic can't place (a tilde followed by a user name, git's `%(prefix)`, a relative "
            + "path, or no value), so Nucleic can't tell which "
        let m35Tail = " your git uses, and committing without it could add files you meant to keep out. This stops commits "
            + "in every project. Write the path in full from the top of the disk, or start it with a tilde and a slash for "
            + "your home folder, then try again. Change counts keep updating."
        cases.append((.profileUnavailable(.usersExcludesFileForm, repositoryHash: hash),
             "Nucleic didn't commit in this repository: your global git config sets `core.excludesFile` " + m35Forms
                + "list of ignored files" + m35Tail))
        cases.append((.profileUnavailable(.usersAttributesFileForm, repositoryHash: hash),
             "Nucleic didn't commit in this repository: your global git config sets `core.attributesFile` " + m35Forms
                + "file attributes" + m35Tail))
        cases.append((.profileUnavailable(.unwritableEntry, repositoryHash: hash),
             m11 + "a git setting couldn't be copied safely)."))
        cases.append((.profileUnavailable(.tooManyFilters, repositoryHash: hash),
             m11 + "the repository defines more than 16 git filters)."))
        cases.append((.profileUnavailable(.excludesOutsideRepository, repositoryHash: hash),
             "Nucleic didn't commit in this repository: its git settings take the list of ignored files (or file "
                + "attributes) from a file outside the repository that your global git config doesn't name. Agents can "
                + "change that setting, so Nucleic could commit files you meant to keep out. Move that file into the "
                + "repository or name it in your global git config. Change counts keep updating."))
        // Round 6h (H3-D159): the agent's route, no command named.
        // Round 6j (class T, H3-D189): no "in its sandbox" outside a text built through `withAgentRoute`.
        let doItThere = " Ask the agent of one of this project's chats to do it."
        cases.append((.shallowWriteInProfile(flag: hostileFlag),
             "Nucleic didn't run git with that option: that option rewrites the repository's record of a shallow clone, "
                + "which Nucleic can't do safely through its private copy of the git settings." + doItThere))
        cases.append((.shallowWriteInProfile(flag: "--deepen"),
             "Nucleic didn't run git with `--deepen`: that option rewrites the repository's record of a shallow clone, "
                + "which Nucleic can't do safely through its private copy of the git settings." + doItThere))
        cases.append((.verbRefusedInProfile(argument: hostileArgument),
             "Nucleic didn't run this command: Nucleic runs git with a private copy of the repository's settings, and "
                + "this command can't run faithfully that way." + doItThere))
        // Round 6g (H3-D142): the refused command is named as git's `<argument>`, no span starting with `git`.
        cases.append((.verbRefusedInProfile(argument: "worktree prune"),
             "Nucleic didn't run git's `worktree prune`: Nucleic runs git with a private copy of the repository's "
                + "settings, and this command can't run faithfully that way." + doItThere))
        cases.append((.partialCloneWrite(repositoryHash: hash),
             "Nucleic didn't change files in this repository: it is a partial clone, and the files it would need are "
                + "fetched from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this "
                + "repository's own network settings). Ask the agent of one of this project's chats to do it, or add a "
                + "full clone (made without `--filter`) as the project instead."))   // round 6j (class T): no "in its sandbox"
        // M14 and M14b, corrected in round 6d (R6-5); round 6h: the agent's route, M50 gone.
        cases.append((.stashWithGitlink(repositoryHash: hash),
             "Nucleic didn't merge into this repository: it would first have to set aside the project folder's "
                + "uncommitted changes, and doing that in a repository with a submodule would run git inside the submodule "
                + "with settings agents can change. Ask the agent of one of this project's chats to commit those changes "
                + "or set them aside, then try again."))   // round 6j (class T): no "in its sandbox"
        cases.append((.mergeWithGitlink(repositoryHash: hash),
             "Nucleic didn't merge in this repository because it has submodules, or because Nucleic couldn't check "
                + "whether it has any. A merge would run each submodule's own git settings on this Mac, and agents can "
                + "change those. Updating by fast-forward still works. To merge, ask the agent of one of this project's "
                + "chats to do the merge."))   // round 6j (class T): M14b', no "in its sandbox"

        // Round 6d's new refusals.
        // Round 6e (review B, B5): M16 leads with the forms that only store the set-aside changes, names the folder to act
        // in ("the repository's folder" without one; the folder's own pin is in `GitRunnerRoundSixETests`), and gives the
        // pre-2.44 way out for an entry in `packed-refs`.
        // Round 6h (H3-D159): the `--quit` commands are for the chat's agent, in its sandbox.
        // Round 6k (class T, RJ5-7): M16'', "one of this project's chats, working in the repository's folder,".
        let autostashTail = " in this repository: git set changes aside there (an autostash) and would bring them back "
            + "by itself, which Nucleic doesn't allow in a repository agents can change. To end what is in progress "
            + "without bringing them back, ask the agent of one of this project's chats, working in the repository's "
            + "folder, \(lead)`git merge --quit`, or, if a rebase is in progress there, \(lead)`git rebase --quit`. The changes "
            + "then stay in the repository's stash list, where the agent can show them or bring them back.\(reason) Then "
            + "try again."
        for (verb, action) in [("merge", "merge"), ("pull", "merge"), ("commit", "commit"), ("rebase", "rebase"),
                               ("stash", "run git"), ("--upload-pack=/tmp/VALUE-MARKER-3", "run git")] {
            cases.append((.autostashPresent(verb: verb, repositoryHash: hash), "Nucleic didn't \(action)" + autostashTail))
        }
        cases.append((.operationInProgress(.merge, occasion: .turnEnd, repositoryHash: hash),
             "Nucleic didn't commit this chat's work in this repository: a merge is unfinished in the chat's worktree. "
                + "The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the agent to finish or "
                + "abort the merge, then send the chat its next message; Nucleic commits at the end of that "
                + "turn."))   // round 6j (class T, H3-D189): this and the three below lose "in its sandbox"
        cases.append((.operationInProgress(.cherryPick, occasion: .ship, repositoryHash: hash),
             "Nucleic didn't commit this chat's work in this repository: a cherry-pick is unfinished in the chat's "
                + "worktree. The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the agent to "
                + "finish or abort the cherry-pick, then ship again."))
        cases.append((.operationInProgress(.revert, occasion: .promote, repositoryHash: hash),
             "Nucleic didn't commit this chat's work in this repository: a revert is unfinished in the chat's worktree. "
                + "The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the agent to finish or "
                + "abort the revert, then promote again."))
        cases.append((.operationInProgress(.merge, occasion: .snapshot, repositoryHash: hash),
             "Nucleic didn't commit this chat's work in this repository: a merge is unfinished in the chat's worktree. "
                + "The chat's changes are still in its worktree, uncommitted; nothing was lost. Ask the agent to finish or "
                + "abort the merge, then try again."))
        cases.append((.unknownExtension(name: "submodulePathConfig", repositoryHash: hash),
             "Nucleic paused git in this repository: it uses the git extension `submodulePathConfig`, which this version "
                + "of Nucleic doesn't support, so Nucleic runs no git in this project until an update supports it. Your own "
                + "git is unaffected."))
        cases.append((.unknownExtension(name: "x/VALUE-MARKER-4", repositoryHash: hash),
             "Nucleic paused git in this repository: it uses a git extension that this version of Nucleic doesn't "
                + "support, so Nucleic runs no git in this project until an update supports it. Your own git is "
                + "unaffected."))
        cases.append((.gitProtocolRemote(remoteName: "origin"),
             "Nucleic doesn't fetch from or push to the remote “origin”: its URL starts with `git:`, git's own protocol, "
                + "which is unencrypted and unauthenticated. Use an https or ssh address for it in the project's Remotes "
                + "settings."))
        for unshown in [nil, "", "-x", "git://h.example/VALUE-MARKER-5", String(repeating: "r", count: 41)] as [String?] {
            cases.append((.gitProtocolRemote(remoteName: unshown),
                 "Nucleic doesn't fetch from or push to this remote: its URL starts with `git:`, git's own protocol, which "
                    + "is unencrypted and unauthenticated. Use an https or ssh address for it in the project's Remotes "
                    + "settings."))
        }
        // Round 6h (H3-D159): Finder steps on the one link.
        let trashLink = "in Finder, move the link itself to the Trash (Finder moves a link, not the folder it points to)"
        let showHidden = "in Finder, press Shift-Command-Period to see hidden items such as `.git`"
        cases.append((.linkedFolder(.worktree),
             "Nucleic didn't create this chat's worktree: the folder where this project keeps its worktrees (by default "
                + "the `worktrees` folder inside `.nucleic` in the project) is reached through a link inside the project, "
                + "so the worktree would land somewhere else. Remove the link (\(trashLink); \(showHidden)), or choose "
                + "another worktree folder in the project's settings."))
        cases.append((.linkedFolder(.chatStart),
             "Nucleic didn't start this chat: a folder it was about to give the chat's container (the folder where this "
                + "project keeps its worktrees, by default the `worktrees` folder inside `.nucleic` in the project) is "
                + "reached through a link inside the project, so the container would get a folder somewhere else. Remove "
                + "the link (\(trashLink); \(showHidden)), or choose another worktree folder in the project's settings."))
        cases.append((.setupDestinationReplaced(.initialise, repositoryHash: nil),
             "Nucleic didn't use the repository it just set up: its folder was replaced while git ran, and it lies "
                + "inside a folder agents can change, so git may have written somewhere else. Nucleic runs no git there "
                + "until you restart it. Check that folder and the folders around it, then restart Nucleic and try again."))
        cases.append((.setupDestinationReplaced(.clone, repositoryHash: hash),
             "Nucleic didn't use the clone it just made: the destination folder was replaced while git ran, and it lies "
                + "inside a folder agents can change, so git may have written somewhere else. Nucleic runs no git there "
                + "until you restart it. Check that folder and the folders around it, then restart Nucleic and try again."))
        // Round 6e (review A1, S3-3): M31b, the change found right before the spawn (git never ran).
        cases.append((.setupDestinationReplaced(.initialise, repositoryHash: nil, beforeSpawn: true),
             "Nucleic didn't set up the repository: a folder on the way to it was replaced before git started, and it lies "
                + "inside a folder agents can change, so git would have written somewhere else. Git didn't run, but "
                + "Nucleic runs no git there until you restart it. Check that folder and the folders around it, then "
                + "restart Nucleic and try again."))
        cases.append((.setupDestinationReplaced(.clone, repositoryHash: hash, beforeSpawn: true),
             "Nucleic didn't make the clone: a folder on the way to its destination was replaced before git started, and "
                + "it lies inside a folder agents can change, so git would have written somewhere else. Git didn't run, "
                + "but Nucleic runs no git there until you restart it. Check that folder and the folders around it, then "
                + "restart Nucleic and try again."))

        // The checked form: at most 40 ASCII letters, digits, `-` and spaces; anything else is not shown.
        let forty = String(repeating: "a", count: 40)
        cases.append((.verbRefusedInProfile(argument: forty),
                      "Nucleic didn't run git's `\(forty)`: Nucleic runs git with a private copy of the repository's "
                        + "settings, and this command can't run faithfully that way." + doItThere))
        for unshown in [forty + "a", "", "commit\t-m", "br\u{E9}nch", "--depth=1", "worktree remove ."] {
            cases.append((.verbRefusedInProfile(argument: unshown),
                          "Nucleic didn't run this command: Nucleic runs git with a private copy of the repository's "
                            + "settings, and this command can't run faithfully that way." + doItThere))
        }

        // Round 6h (wiring A): M51 (§8 of the plan, exact) and the capture limit's refusal (the supervisor's wording,
        // round 6h).
        cases.append((.settingsChangeNotSaved(repositoryHash: hash),
             "Nucleic didn't save this change to the repository's git settings, or saved only part of it: they changed "
                + "while git ran (an agent or another git program wrote the same setting), or Nucleic couldn't lock them "
                + "in time, so Nucleic kept what is there now. Ask the agent of one of this project's chats to show you "
                + "the setting, then try again. If the change renamed or removed a remote, git had already moved or "
                + "removed that remote's branches."))   // round 6j (class T): M51''
        cases.append((.outputTooLarge,   // round 6j (class T): M81'
             "Nucleic didn't use the result of a program it ran for this repository: the program printed more than "
                + "Nucleic reads in one call. If that program was changing the repository, some or all of its change may "
                + "be in place although Nucleic reports a failure. Ask the agent of one of this project's chats to look "
                + "at the repository before you try again."))

        for (refusal, expected) in cases {
            let text = refusal.description
            #expect(text == expected, "\(refusal)")
            #expect(refusal.localizedDescription == text)
            #expect(refusal.errorDescription == text)
            #expect(String(describing: refusal) == text)
            #expect(!text.contains(hash))
            // Round 6h (H3-D159): every backticked span right after `agentCommandLead` is removed first (M21's holds
            // `refs/heads/`); nothing weaker.
            #expect(!Self.withoutAgentCommandSpans(text).contains("/"))
            #expect(!text.contains("VALUE-MARKER"))
            #expect(!text.contains("\n"))
            #expect(!text.contains("secret"))
        }

        // Every case and every reason is covered above (nine before round 6d, six added by it, two by round 6h).
        #expect(Set(cases.map { $0.0.caseName }).count == 17)
        #expect(HostGitProfileFailure.allCases.allSatisfy { failure in
            cases.contains { $0.0 == .profileUnavailable(failure, repositoryHash: hash) }
        })
        #expect(HostGitLocationRefusal.allCases.allSatisfy { refusal in
            cases.contains { if case .location(refusal, _) = $0.0 { return true } else { return false } }
        })
    }

    // Round 6d (honest-use review T1, delta review 6 R6-4 and R6-9): the causes `linkBelowRoot` used to cover each have a
    // refusal and a text of their own, with their own way out: a link or a file git doesn't write (replace it), a shared
    // object store (`git repack -a -d`, then the `alternates` file), too many refs (`git pack-refs --all`, then `git reflog
    // expire`), too many pack files (`git repack -a -d`). No text names another cause's remedy; none says "is a link". The
    // raw value of `linkBelowRoot` is kept (code and tests match on it). Protects the split and each text's remedy.
    @Test func locationTextsAreSplitByCause() {
        func text(_ refusal: HostGitLocationRefusal) -> String {
            HostGitRefusal.location(refusal, repositoryHash: "0badc0de").description
        }
        let link = text(.linkBelowRoot)
        #expect(link.contains("holds a link, or a file of a kind or name git doesn't write there"))
        #expect(link.contains("Nucleic runs no git there until it is removed"))
        #expect(!link.contains("repack") && !link.contains("pack-refs") && !link.contains("alternates"))
        #expect(!link.contains("is a link"))
        // Round 6h (H3-D159): the remedies are for the chat's agent, right after the fixed lead.
        let lead = HostGitRefusal.agentCommandLead
        let shared = text(.sharedObjectStore)
        #expect(shared.contains("\(lead)`git repack -a -d`") && shared.contains("`alternates`"))
        #expect(!shared.contains("link"))
        let refs = text(.tooManyRefs)
        #expect(refs.contains("\(lead)`git pack-refs --all`") && refs.contains("expire old reflog entries"))
        #expect(refs.contains("50,000"))
        #expect(!refs.contains("link") && !refs.contains("alternates"))
        let packs = text(.tooManyPacks)
        #expect(packs.contains("\(lead)`git repack -a -d`") && packs.contains("10,000"))
        #expect(!packs.contains("link") && !packs.contains("alternates"))
        #expect(Set([link, shared, refs, packs]).count == 4)
        for each in [link, shared, refs, packs] {
            #expect(!Self.withoutAgentCommandSpans(each).contains("/"))
            #expect(!each.contains("0badc0de"))
            for dash in ["\u{2014}", "\u{2013}", "\u{2012}", " - "] {
                #expect(!each.contains(dash), "dash \(dash)")
            }
            #expect(each.hasSuffix("."))
        }
        // Two sentences for the link text: a full stop followed by a space ends one (`.git` is no full stop).
        #expect(link.components(separatedBy: ". ").count == 2, "\(link)")
        #expect(HostGitLocationRefusal.linkBelowRoot.rawValue
            == "the repository's git folder holds a link, a shared object store, or an unexpected file")
        // The limits the texts quote are the resolver's (`ResolverRefs.maxEntries`, `ResolverNames.maxPackEntries`).
        #expect(HostGitLocationRefusal.refEntryLimit == 50_000)
        #expect(HostGitLocationRefusal.packFolderEntryLimit == 10_000)
    }

    // Round 6d (T2, M3): a `.git` file pointing at a separate git directory has its own text, which names the way out and
    // never recommends `git worktree repair`; the text for a `.git` of the wrong kind no longer recommends it either. Only
    // the worktree pointer that does not name the project's own git folder (M3 proper) keeps it. Protects the correction.
    @Test func worktreeRepairIsRecommendedOnlyForAMovedWorktree() {
        let hash = "0badc0de"
        // Round 6h (H3-D159): for the chat's agent, right after the fixed lead.
        #expect(HostGitRefusal.location(.pointerMismatch, repositoryHash: hash).description.contains(
            HostGitRefusal.agentCommandLead + "`git worktree repair`"))
        for refusal in HostGitLocationRefusal.allCases where refusal != .pointerMismatch {
            #expect(!HostGitRefusal.location(refusal, repositoryHash: hash).description.contains("worktree repair"),
                    "\(refusal)")
        }
        let separate = HostGitRefusal.location(.separateGitDirectory, repositoryHash: hash).description
        #expect(separate.contains("a separate git directory, or a submodule of another repository"))
        // Round 6h (Z6g-12): names no folder to move.
        #expect(separate.contains("add the repository that owns that git folder as the project instead"))
        #expect(separate.contains("don't move or add the folder the file names"))
        // M8 (T3) no longer says "for sandboxed chats" and says what to do.
        let layout = HostGitRefusal.location(.unsupportedLayout, repositoryHash: hash).description
        #expect(!layout.contains("for sandboxed chats"))
        #expect(layout.contains("Add the main repository's own folder as the project instead."))
        // Rules 1 and 5: reftable names its cure and says support returns; the alias names the way out.
        let reftable = HostGitRefusal.location(.reftable, repositoryHash: hash).description
        // Round 6h (H3-D159): the commands are for the chat's agent, right after the fixed lead.
        #expect(reftable.contains(HostGitRefusal.agentCommandLead + "`git refs migrate --ref-format=files`"))
        #expect(reftable.contains("git 2.46 or newer"))
        #expect(reftable.contains("will return"))
        // Round 6g (H3-D142): the alias's way out writes HEAD only (`symbolic-ref`), never a checkout.
        let alias = HostGitRefusal.location(.symbolicBranch, repositoryHash: hash).description
        #expect(alias.contains("that changes no file"))
        #expect(alias.contains(HostGitRefusal.agentCommandLead + "`git symbolic-ref HEAD refs/heads/`"))
        #expect(!alias.contains("switch") && !alias.contains("Check out"))
    }

    // Round 6d (delta review 9's and part J-2's lists of posters without a detail code): every location refusal has a
    // fixed, distinct detail code that maps back to it; the five older codes are the ones the runner's log lines use
    // (`HostGitRunnerLog.code`, `HostGitProfile`'s `logCode`); the notice kind follows the refusal (none for
    // `noRepository`). Every profile failure's code is its raw value; exactly the two staging failures refuse staging only.
    // Protects `detailCode`, `init(detailCode:)`, `noticeKind`, the raw values posters and the banner match on.
    @Test func detailCodesAreFixedAndMapBack() {
        let codes: [HostGitLocationRefusal: String] = [
            .pointerMismatch: "pointer-mismatch", .gitEntryNotRegular: "git-entry-not-regular",
            .noRepository: "no-repository", .unsupportedLayout: "unsupported-layout", .linkBelowRoot: "link-below-root",
            .sharedObjectStore: "shared-object-store", .tooManyRefs: "too-many-refs", .tooManyPacks: "too-many-packs",
            .reftable: "reftable", .symbolicBranch: "symbolic-branch", .separateGitDirectory: "separate-git-dir",
            // Round 6e (review A2, A2-4c).
            .lfsStoreTooLarge: "lfs-store-too-large",
            // Round 6f (review RA S3-2; review RB RB-11); round 6g (RA6f-5): `readTimedOut`, LOG2's own code.
            .unreadableState: "unreadable-state", .readTimedOut: "read-timed-out",
        ]
        #expect(codes.count == HostGitLocationRefusal.allCases.count)
        for refusal in HostGitLocationRefusal.allCases {
            #expect(refusal.detailCode == codes[refusal], "\(refusal)")
            #expect(HostGitLocationRefusal(detailCode: refusal.detailCode) == refusal)
        }
        #expect(HostGitLocationRefusal(detailCode: "no-such-code") == nil)
        #expect(HostGitLocationRefusal(detailCode: "") == nil)
        #expect(HostGitLocationRefusal.noRepository.noticeKind == nil)
        #expect(HostGitLocationRefusal.unsupportedLayout.noticeKind == .unsupportedLayout)
        for refusal in HostGitLocationRefusal.allCases where refusal != .noRepository && refusal != .unsupportedLayout {
            #expect(refusal.noticeKind == .locationRefused, "\(refusal)")
        }

        #expect(HostGitProfileFailure.usersExcludesInsideRoot.rawValue == "users-excludes-inside")
        #expect(HostGitProfileFailure.repositoryBusy.rawValue == "busy")
        // Round 6e (review A2, A2-7): the two unplaceable spellings of the user's own value refuse staging only too.
        #expect(HostGitProfileFailure.usersExcludesFileForm.rawValue == "users-excludes-form")
        #expect(HostGitProfileFailure.usersAttributesFileForm.rawValue == "users-attributes-form")
        let stagingOnly: Set<HostGitProfileFailure> = [
            .excludesOutsideRepository, .usersExcludesInsideRoot, .usersExcludesFileForm, .usersAttributesFileForm,
        ]
        for failure in HostGitProfileFailure.allCases {
            #expect(failure.detailCode == failure.rawValue)
            #expect(failure.refusesStagingOnly == stagingOnly.contains(failure))
        }
        #expect(HostGitPendingOperation.allCases.map(\.rawValue) == ["merge", "cherry-pick", "revert", "rebase"])
        #expect(HostGitCommitOccasion.allCases.map(\.rawValue) == ["turn-end", "ship", "promote", "snapshot"])
        // Round 6e (review B8): one M29 text per kind of operation (removal, restore, the trunk, a promotion).
        #expect(HostGitLinkedFolderStep.allCases.map(\.rawValue)
            == ["worktree", "chat-start", "worktree-removal", "worktree-restore", "trunk-folder", "promotion-folder"])
        #expect(HostGitSetupVerb.allCases.map(\.rawValue) == ["init", "clone"])
        #expect(HostGitRefusal.autostashAction("pull") == "merge")
        #expect(HostGitRefusal.autostashAction("cherry-pick") == "run git")
    }

    // Round 6d, the brief's test: every refusal case, built from every value of its enums and hostile values where it takes
    // a string, has a text that is not empty, ends with a full stop, holds no path, hash, line break or value marker, and
    // no internal identifier outside backticks: no camelCase word, no word with `_`, and none of the fixed detail codes or
    // raw values a poster passes. What a backtick span holds is a command or a file name the user types or looks for.
    @Test func everyRefusalCaseHasAPlainText() {
        let hash = "0badc0de"
        var refusals: [HostGitRefusal] = [
            .gitLFSMissing, .quarantined(repositoryHash: hash), .shallowWriteInProfile(flag: "--deepen"),
            .shallowWriteInProfile(flag: "--shallow-since=/VALUE-MARKER"), .verbRefusedInProfile(argument: "worktree prune"),
            .verbRefusedInProfile(argument: "/VALUE-MARKER"), .partialCloneWrite(repositoryHash: hash),
            .stashWithGitlink(repositoryHash: hash), .mergeWithGitlink(repositoryHash: hash),
            .unknownExtension(name: "worktreeConfig", repositoryHash: hash),
            .unknownExtension(name: "/VALUE-MARKER", repositoryHash: hash),
            .gitProtocolRemote(remoteName: "origin"), .gitProtocolRemote(remoteName: "/VALUE-MARKER"),
            .gitProtocolRemote(remoteName: nil),
        ]
        refusals += HostGitLocationRefusal.allCases.flatMap { [
            HostGitRefusal.location($0, repositoryHash: hash), .location($0, repositoryHash: nil),
        ] }
        refusals += HostGitProfileFailure.allCases.map { HostGitRefusal.profileUnavailable($0, repositoryHash: hash) }
        refusals += ["merge", "pull", "commit", "rebase", "/VALUE-MARKER", ""].map {
            HostGitRefusal.autostashPresent(verb: $0, repositoryHash: hash)
        }
        for operation in HostGitPendingOperation.allCases {
            for occasion in HostGitCommitOccasion.allCases {
                refusals.append(.operationInProgress(operation, occasion: occasion, repositoryHash: hash))
            }
        }
        refusals += HostGitLinkedFolderStep.allCases.map { HostGitRefusal.linkedFolder($0) }
        refusals += HostGitSetupVerb.allCases.flatMap { [
            HostGitRefusal.setupDestinationReplaced($0, repositoryHash: nil), .setupDestinationReplaced($0, repositoryHash: hash),
        ] }
        #expect(Set(refusals.map(\.caseName)).count == 15)

        let fixedCodes = Set(HostGitLocationRefusal.allCases.map(\.detailCode) + HostGitProfileFailure.allCases.map(\.rawValue)
            + HostGitCommitOccasion.allCases.map(\.rawValue) + HostGitLinkedFolderStep.allCases.map(\.rawValue))
            .subtracting(["reftable", "busy", "ship", "promote", "snapshot", "worktree", "merge", "revert"])
        for refusal in refusals {
            let text = refusal.description
            #expect(text.count > 40, "\(refusal)")
            #expect(text.hasSuffix("."), "\(refusal)")
            // No path may appear. Round 6h (H3-D159): every backticked span right after `agentCommandLead` is removed
            // first (`refs/heads/` in M21).
            #expect(!Self.withoutAgentCommandSpans(text).contains("/"), "\(refusal)")
            #expect(!text.contains("\n"), "\(refusal)")
            #expect(!text.contains(hash), "\(refusal)")
            #expect(!text.contains("VALUE-MARKER"), "\(refusal)")
            #expect(text.first?.isUppercase == true, "\(refusal)")
            #expect(!text.contains("!"), "\(refusal)")
            let outside = Self.outsideBackticks(text)
            for word in outside.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" && $0 != "-" }) {
                let plain = String(word)
                #expect(!plain.contains("_"), "\(refusal): \(plain)")
                #expect(!fixedCodes.contains(plain), "\(refusal): \(plain)")
                let camel = plain.dropFirst().contains(where: \.isUppercase) && plain.first?.isLowercase == true
                #expect(!camel, "\(refusal): \(plain)")
            }
        }
    }

    /// Round 6h (H3-D159, the plan's rule for the "no `/`" checks; was `withoutGuardedSpans`): `text` with every
    /// backticked span that comes right after `HostGitRefusal.agentCommandLead` removed (backticks included); every other
    /// span and all text outside spans are kept.
    static func withoutAgentCommandSpans(_ text: String) -> String {
        let lead = HostGitRefusal.agentCommandLead
        let pieces = text.components(separatedBy: "`")
        var result = ""
        for (index, piece) in pieces.enumerated() {
            let isSpan = index % 2 == 1 && index < pieces.count - 1
            if isSpan && pieces[index - 1].hasSuffix(lead) { continue }
            result += isSpan ? "`" + piece + "`" : piece
        }
        return result
    }

    /// `text` with every backtick span removed.
    private static func outsideBackticks(_ text: String) -> String {
        var result = ""
        var inside = false
        for character in text {
            if character == "`" {
                inside.toggle()
            } else if !inside {
                result.append(character)
            }
        }
        return result
    }

    // Round 5a (delta review 5, `h3-d-fix-3.md` item 5): the merge gate refuses a merge or pull that is not a fast-forward when
    // the index holds a submodule, and has a refusal of its own: the stash refusal's "uncommitted changes" is wrong for a
    // merge. The text says what happened (no merge here, because of submodules), why (each submodule's own git settings run
    // on this Mac, and agents can change them), what still works (a fast-forward) and what to do (merge in the terminal); in
    // four sentences, with no path, no submodule name, no hash and no dash as punctuation. The two refusals differ and the
    // stash text is unchanged. Protects `mergeWithGitlink` and its description.
    @Test func mergeWithGitlinkHasItsOwnText() {
        let hash = "0badc0de"
        let merge = HostGitRefusal.mergeWithGitlink(repositoryHash: hash)
        let stash = HostGitRefusal.stashWithGitlink(repositoryHash: hash)
        let text = merge.description
        #expect(merge != stash)
        #expect(text != stash.description)
        #expect(text.contains("didn't merge in this repository because it has submodules"))
        // Round 6d (R6-5): the gate also refuses when it couldn't read the checked copy.
        #expect(text.contains("or because Nucleic couldn't check whether it has any"))
        #expect(text.contains("each submodule's own git settings on this Mac"))
        #expect(text.contains("agents can change those"))
        #expect(text.contains("Updating by fast-forward still works"))
        // Round 6h (H3-D159): the merge is for the chat's agent, in its sandbox.
        #expect(text.contains("To merge, ask the agent of one of this project's chats to do the merge."))   // round 6j (class T)
        #expect(!text.contains("uncommitted"))
        #expect(!text.contains("/"))
        #expect(!text.contains(hash))
        #expect(!text.contains("\n"))
        for dash in ["\u{2014}", "\u{2013}", "\u{2012}", " - "] {
            #expect(!text.contains(dash), "dash \(dash)")
        }
        // Round 6h (H3-D159): M50 is gone; four sentences again.
        #expect(text.components(separatedBy: ". ").count == 4, "\(text)")
        #expect(!text.lowercased().contains("terminal"))
        #expect(text.hasSuffix("."))
        #expect(merge.localizedDescription == text)
        #expect(String(describing: merge) == text)
        // The stash text keeps speaking of uncommitted changes.
        #expect(stash.description.contains("uncommitted changes"))
        #expect(HostGitNotice.Kind.mergeGitlink.rawValue == "mergeGitlink")
        #expect(HostGitNotice.Kind.mergeGitlink != HostGitNotice.Kind.stashGitlink)
    }

    // MARK: Snapshot (sections 3.2, 3.6.6, 3.8 step 4)

    @Test func nestedRootDetection() throws {
        let pure = HostGitTrustSnapshot(
            recordedCommonDirectories: [],
            agentWritableRoots: ["/r/control", "/r/sessions", "/r/a", "/r/a/b"],
            exemptCommonDirectories: [])
        #expect(pure.isNestedInAnotherRoot("/r/a/b"))
        #expect(pure.isNestedInAnotherRoot("/r/control/session-project"))
        #expect(!pure.isNestedInAnotherRoot("/r/a"))
        #expect(!pure.isNestedInAnotherRoot("/r/control"))
        #expect(!pure.isNestedInAnotherRoot("/r/ab"))
        #expect(!pure.isNestedInAnotherRoot("/r"))
        #expect(pure.isInsideAgentWritableRoot("/r/a"))
        #expect(pure.isInsideAgentWritableRoot("/r/a/b/c"))
        #expect(!pure.isInsideAgentWritableRoot("/r/ab"))
        #expect(!pure.isInsideAgentWritableRoot("/r"))
        #expect(!pure.isInsideAgentWritableRoot("/r/sessions-old"))

        #if !os(Windows)
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let sessionProject = try scratch.directory("control/session-project")
        let outer = try scratch.directory("code/outer")
        let inner = try scratch.directory("code/outer/inner")
        let snapshot = scratch.snapshot([
            project(sessionProject),
            project(outer, sandbox: ProjectSandbox(enabled: true)),
            project(inner, sandbox: ProjectSandbox(enabled: true)),
        ])
        #expect(snapshot.isNestedInAnotherRoot(sessionProject))
        #expect(snapshot.isNestedInAnotherRoot(inner))
        #expect(!snapshot.isNestedInAnotherRoot(outer))
        #expect(!snapshot.isNestedInAnotherRoot(scratch.path("control")))
        #expect(!snapshot.isNestedInAnotherRoot(scratch.path("sessions")))
        #endif
    }

    /// Review 2, S2: a path is compared with the roots in one form on both sides, so a spelling that differs only in
    /// letter case is inside (and a root's own variant is not "another" root). Pure: runs on every volume.
    @Test func rootComparisonsIgnoreLetterCase() {
        let snapshot = HostGitTrustSnapshot(
            recordedCommonDirectories: [],
            agentWritableRoots: ["/r/Code/S", "/r/code/S/Inner"],
            exemptCommonDirectories: [])
        #expect(snapshot.isInsideAgentWritableRoot("/r/code/s/x"))
        #expect(snapshot.isInsideAgentWritableRoot("/R/CODE/S"))
        #expect(!snapshot.isInsideAgentWritableRoot("/r/code/s2"))
        #expect(!snapshot.isInsideAgentWritableRoot("/r/code"))
        #expect(!snapshot.isNestedInAnotherRoot("/r/code/s"))
        #expect(snapshot.isNestedInAnotherRoot("/r/CODE/s/inner"))
        #expect(snapshot.isNestedInAnotherRoot("/r/code/s/other"))
        #expect(!snapshot.isNestedInAnotherRoot("/r/code"))

        // The two Unicode normal forms are one name (Swift's comparison already treats them so; pinned here).
        let composed = HostGitTrustSnapshot(
            recordedCommonDirectories: [], agentWritableRoots: ["/r/caf\u{E9}"], exemptCommonDirectories: [])
        #expect(composed.isInsideAgentWritableRoot("/r/cafe\u{301}/x"))
        #expect(composed.isInsideAgentWritableRoot("/r/CAF\u{C9}/x"))
        #expect(!composed.isNestedInAnotherRoot("/r/cafe\u{301}"))
    }

    #if !os(Windows)
    @Test func trustSnapshotFromProjects() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let boxed = try scratch.directory("code/boxed")
        let boxedTrees = try scratch.directory("code/boxed/.nucleic/worktrees")
        let boxedElsewhere = try scratch.directory("code/boxed2")
        let plain = try scratch.directory("code/plain")
        let archived = try scratch.directory("code/old")

        let customBase = project(boxedElsewhere, sandbox: ProjectSandbox(enabled: true), worktreeBase: scratch.path("trees"))
        let projects = [
            project(boxed, sandbox: ProjectSandbox(enabled: true)),
            customBase,
            project(scratch.path("code/./plain/")),
            project(archived, archived: true),
        ]
        let snapshot = HostGitTrustSnapshot.make(
            projects: projects, controlBase: scratch.path("code/../control"), sessionsRoot: sessions + "/")

        #expect(snapshot.agentWritableRoots == [
            control, sessions, boxed, boxedTrees, boxedElsewhere, customBase.resolvedWorktreeBase,
        ])
        #expect(snapshot.recordedCommonDirectories == [
            git(boxed), git(boxedElsewhere), git(plain), git(archived),
        ])
        #expect(snapshot.exemptCommonDirectories == [git(plain), git(archived)])
        #expect(snapshot.keepsRepositoryPrograms(commonDirectory: git(plain)))
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(boxed)))
        #expect(snapshot.isInsideAgentWritableRoot(boxed + "/src"))
        #expect(!snapshot.isInsideAgentWritableRoot(plain))

        let initial = HostGitTrustSnapshot.initial(controlBase: scratch.path("code/../control"), sessionsRoot: sessions + "/")
        #expect(initial.agentWritableRoots == [control, sessions])
        #expect(initial.recordedCommonDirectories.isEmpty)
        #expect(initial.exemptCommonDirectories.isEmpty)
    }

    @Test func snapshotFollowsLinksAboveRoots() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        try scratch.directory("control")
        try scratch.directory("sessions")
        let target = try scratch.directory("volume/proj")
        let sandboxedTarget = try scratch.directory("volume/sproj")
        let relativeTarget = try scratch.directory("volume/rproj")
        try scratch.directory("home")
        try scratch.link("home/code", to: scratch.path("volume"))
        try scratch.link("home/rel", to: "../volume")

        let snapshot = scratch.snapshot([
            project(scratch.path("home/code/proj")),
            project(scratch.path("home/code/sproj"), sandbox: ProjectSandbox(enabled: true)),
            project(scratch.path("home/rel/rproj")),
        ])
        #expect(snapshot.recordedCommonDirectories == [git(target), git(sandboxedTarget), git(relativeTarget)])
        #expect(snapshot.agentWritableRoots.contains(sandboxedTarget))
        #expect(!snapshot.agentWritableRoots.contains(scratch.path("home/code/sproj")))
        #expect(snapshot.exemptCommonDirectories == [git(target), git(relativeTarget)])
    }

    @Test func workTreeIdentityIsLstat() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let tree = try scratch.directory("tree")
        let link = try scratch.link("tree-link", to: tree)
        let dangling = try scratch.link("dangling", to: scratch.path("missing"))

        let treeIdentity = try #require(HostGitLocationIdentity.workTreeIdentity(tree))
        let linkIdentity = try #require(HostGitLocationIdentity.workTreeIdentity(link))
        #expect(treeIdentity != linkIdentity)

        var treeInfo = stat()
        #expect(lstat(tree, &treeInfo) == 0)
        #expect(treeIdentity == SessionFileOpen.Identity(treeInfo))
        var linkInfo = stat()
        #expect(lstat(link, &linkInfo) == 0)
        #expect(linkIdentity == SessionFileOpen.Identity(linkInfo))

        #expect(HostGitLocationIdentity.workTreeIdentity(dangling) != nil)
        #expect(HostGitLocationIdentity.workTreeIdentity(scratch.path("missing")) == nil)
    }

    // MARK: The exemption for projects never sandboxed (owner answer e7, H3-D44, H3-D49)

    @Test func exemptionEndsWhenSandboxStored() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/p")

        let never = project(root)
        let neverSnapshot = scratch.snapshot([never])
        #expect(neverSnapshot.exemptCommonDirectories == [git(root)])
        #expect(neverSnapshot.keepsRepositoryPrograms(commonDirectory: git(root)))
        #expect(!neverSnapshot.agentWritableRoots.contains(root))

        var stored = never
        stored.sandbox = ProjectSandbox(enabled: false)
        let storedSnapshot = scratch.snapshot([stored])
        #expect(storedSnapshot.recordedCommonDirectories == [git(root)])
        #expect(storedSnapshot.exemptCommonDirectories.isEmpty)
        #expect(!storedSnapshot.keepsRepositoryPrograms(commonDirectory: git(root)))
        // Review 2, S3: a stored sandbox, even a disabled one, keeps the folder a root (a container may still run).
        #expect(storedSnapshot.agentWritableRoots.contains(root))

        var enabled = never
        enabled.sandbox = ProjectSandbox(enabled: true)
        let enabledSnapshot = scratch.snapshot([enabled])
        #expect(enabledSnapshot.exemptCommonDirectories.isEmpty)
        #expect(enabledSnapshot.agentWritableRoots.contains(root))

        // Merging the stored record into the exempt snapshot ends the exemption too.
        #expect(neverSnapshot.merging(projects: [stored]).exemptCommonDirectories.isEmpty)
    }

    @Test func exemptSetExcludesControlAndNestedProjects() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let inTestControl = try scratch.directory("control/ctl")
        let disabled = try scratch.directory("code/disabled")
        let outer = try scratch.directory("code/outer")
        let nested = try scratch.directory("code/outer/inner")
        let shared = try scratch.directory("code/shared")
        let plain = try scratch.directory("code/plain")
        // A Nucleic Control project by path, as a real folder: `Project.isNucleicControlled` compares the path with
        // `ProjectCloner.controlBase`, which in a test process is the temporary folder `TestProcessGuards.install()` made
        // (DEBUG seam `ProjectCloner.ControlBaseCache.testControlBase` / `testProcessDefault`), never the user's
        // `~/.nucleic/control`. The test refuses to go on unless the base is redirected, creates the folder below it and
        // removes it again.
        TestProcessGuards.install()
        try #require(
            ProjectCloner.ControlBaseCache.testRedirectedBase != nil,
            "the control base is not redirected: this test must not create anything below the real one")
        let controlContainer = ProjectCloner.controlBase + "/nucleic-tests-\(UUID().uuidString)"
        let control = controlContainer + "/repo"
        try #require(!FileManager.default.fileExists(atPath: controlContainer), "\(controlContainer) must not exist")
        try FileManager.default.createDirectory(atPath: control, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: controlContainer) }
        let controlProject = project(control)
        #expect(controlProject.isNucleicControlled)

        let snapshot = scratch.snapshot([
            controlProject,
            project(inTestControl),
            project(disabled, sandbox: ProjectSandbox(enabled: false)),
            project(outer, sandbox: ProjectSandbox(enabled: true)),
            project(nested),
            project(shared),
            project(shared, sandbox: ProjectSandbox(enabled: true)),
            project(plain),
        ])
        #expect(snapshot.exemptCommonDirectories == [git(plain)])
        #expect(snapshot.recordedCommonDirectories.isSuperset(of: [
            git(inTestControl), git(disabled), git(outer), git(nested), git(shared), git(plain),
        ]))
        #expect(snapshot.exemptCommonDirectories.isSubset(of: snapshot.recordedCommonDirectories))
    }

    /// Review 2, S3: roots come from every project with a stored sandbox (or Nucleic Control), not only while the sandbox
    /// is in effect, so a container started before the switch-off still mounts only roots; a never-sandboxed project
    /// nested in such a folder is not exempt.
    @Test func rootsKeptAfterSandboxSwitchedOff() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("code/p")
        let trees = try scratch.directory("code/p/.nucleic/worktrees")
        let nested = try scratch.directory("code/p/vendored")
        let other = try scratch.directory("code/q")
        let otherTrees = try scratch.directory("trees/q")

        let switchedOff = project(root, sandbox: ProjectSandbox(enabled: false))
        let switchedOffPerSession = project(
            other, sandbox: ProjectSandbox(enabled: false, perSessionContainers: true), worktreeBase: scratch.path("trees"))
        #expect(switchedOff.effectiveSandbox == nil)
        #expect(switchedOffPerSession.effectiveSandbox == nil)

        let snapshot = scratch.snapshot([switchedOff, switchedOffPerSession, project(nested)])
        #expect(snapshot.agentWritableRoots.contains(root))
        #expect(snapshot.agentWritableRoots.contains(trees))
        #expect(snapshot.agentWritableRoots.contains(other))
        #expect(snapshot.agentWritableRoots.contains(otherTrees))
        #expect(snapshot.recordedCommonDirectories.contains(git(nested)))
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(nested)))
        #expect(snapshot.exemptCommonDirectories.isEmpty)

        // Switched on, then off again: the merge keeps every root it had.
        var switchedOn = switchedOff
        switchedOn.sandbox = ProjectSandbox(enabled: true)
        let enabled = scratch.snapshot([switchedOn, project(nested)])
        let afterSwitch = enabled.merging(projects: [switchedOff, project(nested)])
        #expect(Set(afterSwitch.agentWritableRoots).isSuperset(of: enabled.agentWritableRoots))
        #expect(afterSwitch.exemptCommonDirectories.isEmpty)
    }

    /// Review 2, M2: a worktree base whose path has a link below another root (here a custom base inside the control base)
    /// is dropped by the bounded resolution, but the container mounts its fully resolved form, so that form is a root,
    /// whether the link's target exists yet or not.
    @Test func mountedWorktreeBaseBehindALinkIsARoot() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        try scratch.directory("control")
        let p = try scratch.directory("code/p")
        let treesTarget = try scratch.directory("elsewhere-trees/p")
        try scratch.link("control/trees-link", to: scratch.path("elsewhere-trees"))
        let r = try scratch.directory("code/r")
        try scratch.link("control/missing-link", to: scratch.path("not-yet"))

        let throughLink = project(p, sandbox: ProjectSandbox(enabled: true), worktreeBase: scratch.path("control/trees-link"))
        let throughDangling = project(
            r, sandbox: ProjectSandbox(enabled: true), worktreeBase: scratch.path("control/missing-link"))
        let snapshot = scratch.snapshot([throughLink, throughDangling])

        #expect(snapshot.agentWritableRoots.contains(treesTarget))
        #expect(snapshot.agentWritableRoots.contains(scratch.path("not-yet/r")))
        for share in SessionController.vmShareRoots(for: throughLink) {
            let source = try #require(realPathOf(share))
            #expect(snapshot.isInsideAgentWritableRoot(source))
        }
        #expect(snapshot.recordedCommonDirectories == [git(p), git(r)])
        #expect(snapshot.exemptCommonDirectories.isEmpty)
    }

    /// Review 2, S2: a never-sandboxed project recorded in another letter case than the sandboxed root above it lies inside
    /// that root, so it is not exempt; its common directory is recorded in the file system's spelling as well.
    @Test(.enabled(if: temporaryVolumeIgnoresCase()))
    func caseVariantNestedProjectNotExempt() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let s = try scratch.directory("code/S")
        let sub = try scratch.directory("code/S/sub")
        let variant = scratch.path("CODE/s/sub")

        let snapshot = scratch.snapshot([project(s, sandbox: ProjectSandbox(enabled: true)), project(variant)])
        #expect(snapshot.exemptCommonDirectories.isEmpty)
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(variant)))
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(sub)))
        #expect(snapshot.recordedCommonDirectories.contains(git(sub)))
        #expect(snapshot.recordedCommonDirectories.contains(git(variant)))
    }

    /// Review 2, S2: a root recorded in another letter case is listed in the walked spelling and in the file system's; neither
    /// counts as another root enclosing the other.
    @Test(.enabled(if: temporaryVolumeIgnoresCase()))
    func rootsListedInTheFileSystemSpelling() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let onDisk = try scratch.directory("code/Proj")
        let recorded = scratch.path("CODE/proj")

        let snapshot = scratch.snapshot([project(recorded, sandbox: ProjectSandbox(enabled: true))])
        #expect(snapshot.agentWritableRoots.contains(recorded))
        #expect(snapshot.agentWritableRoots.contains(onDisk))
        #expect(!snapshot.isNestedInAnotherRoot(onDisk))
        #expect(!snapshot.isNestedInAnotherRoot(recorded))
        #expect(snapshot.isNestedInAnotherRoot(onDisk + "/.nucleic/worktrees"))
        #expect(snapshot.recordedCommonDirectories.contains(git(onDisk)))
        #expect(snapshot.recordedCommonDirectories.contains(git(recorded)))
    }

    // MARK: merging(projects:)

    @Test func mergingEqualsMakeOverTheUnion() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let a = try scratch.directory("code/a")
        try scratch.directory("code/a/.nucleic/worktrees")
        let b = try scratch.directory("code/b")
        try scratch.directory("code/b/.nucleic/worktrees")
        let c = try scratch.directory("code/b/c")

        let plainA = project(a)
        let boxedB = project(b, sandbox: ProjectSandbox(enabled: true))
        let nestedC = project(c)
        let boxedSharingA = project(a, sandbox: ProjectSandbox(enabled: true))

        let first = scratch.snapshot([plainA, boxedB])
        #expect(first.exemptCommonDirectories == [git(a)])

        let union = scratch.snapshot([plainA, boxedB, nestedC, boxedSharingA])
        let merged = first.merging(projects: [nestedC, boxedSharingA])
        #expect(merged == union)
        #expect(merged.exemptCommonDirectories.isEmpty)
        #expect(merged.recordedCommonDirectories == [git(a), git(b), git(c)])

        #expect(first.merging(projects: [plainA, boxedB]) == first)
        #expect(first.merging(projects: []) == first)
        let initial = HostGitTrustSnapshot.initial(controlBase: scratch.path("control"), sessionsRoot: scratch.path("sessions"))
        #expect(initial.merging(projects: [plainA, boxedB]) == first)
    }

    @Test func mergingKeepsAResolvedTargetWhenANewRootEnclosesItsLink() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let target = try scratch.directory("outside/target")
        let code = try scratch.directory("code")
        try scratch.link("code/L", to: target)

        let old = scratch.snapshot([project(scratch.path("code/L"))])
        #expect(old.recordedCommonDirectories == [git(target)])
        #expect(old.exemptCommonDirectories == [git(target)])

        // A sandboxed project now encloses the link. `make` over the union would drop the project (a link below a root);
        // `merging` keeps it under its resolved target, which lies outside every root (the safe side; see `merging`).
        let merged = old.merging(projects: [project(code, sandbox: ProjectSandbox(enabled: true))])
        #expect(merged.agentWritableRoots.contains(code))
        #expect(merged.recordedCommonDirectories == [git(target), git(code)])
        #expect(merged.exemptCommonDirectories == [git(target)])
        #expect(!merged.isInsideAgentWritableRoot(target))
    }
    #endif
}

#if !os(Windows)
/// These tests reach the snapshot's LOG2 line (`HostGitNotices.repositoryHash` and `HostGitNotices.log`, part C): run them
/// only after part C is written.
@Suite("Host git types: after part C")
struct HostGitTypesAfterPartCTests {
    @Test func snapshotDropsLinkedControlRoot() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")
        let good = try scratch.directory("control/good")
        let elsewhere = try scratch.directory("elsewhere/proj")
        let elsewhereSecond = try scratch.directory("elsewhere/proj2")
        try scratch.link("control/proj", to: elsewhere)
        try scratch.link("control/dirlink", to: scratch.path("elsewhere"))

        let snapshot = scratch.snapshot([
            project(good, sandbox: ProjectSandbox(enabled: true)),
            project(scratch.path("control/proj"), sandbox: ProjectSandbox(enabled: true)),
            project(scratch.path("control/dirlink/proj2")),
        ])
        #expect(snapshot.recordedCommonDirectories == [git(good)])
        // Review 2, M2: the linked folder's target is what that project's container mounts, so it is a root, although the
        // project itself stays unrecorded (every call into it is refused by the location rule).
        #expect(snapshot.agentWritableRoots == [control, sessions, good, elsewhere])
        #expect(!snapshot.agentWritableRoots.contains(elsewhereSecond))
        #expect(!snapshot.recordedCommonDirectories.contains(git(elsewhere)))
        #expect(!snapshot.recordedCommonDirectories.contains(git(elsewhereSecond)))
        #expect(snapshot.exemptCommonDirectories.isEmpty)
    }

    /// Review 2, M2: every host folder a container of a sandboxed project mounts read-write lies inside a root, for a
    /// per-session Control folder replaced by a link inside the control base, a sandboxed project behind a link inside
    /// another sandboxed root, a custom worktree base behind a link inside the control base, and a project reached
    /// through a link above every root. The mount sources are the product's own (`SessionController.vmShareRoots`, the
    /// expressions the per-session container spec and the VM shares use), brought to the snapshot's form with `realpath`.
    @Test func snapshotRootsCoverEveryContainerMount() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let control = try scratch.directory("control")
        let sessions = try scratch.directory("sessions")

        let target = try scratch.directory("elsewhere/target")
        try scratch.directory("elsewhere/target/.nucleic/worktrees")
        try scratch.link("control/b", to: target)
        let perSession = project(
            scratch.path("control/b"), sandbox: ProjectSandbox(enabled: true, perSessionContainers: true))

        let outer = try scratch.directory("code/outer")
        try scratch.directory("code/outer/.nucleic/worktrees")
        let innerTarget = try scratch.directory("away/inner")
        try scratch.directory("away/inner/.nucleic/worktrees")
        try scratch.link("code/outer/inner", to: innerTarget)
        let outerProject = project(outer, sandbox: ProjectSandbox(enabled: true))
        let inner = project(scratch.path("code/outer/inner"), sandbox: ProjectSandbox(enabled: true))

        let treesTarget = try scratch.directory("trees-target/c")
        try scratch.link("control/trees", to: scratch.path("trees-target"))
        let c = try scratch.directory("code/c")
        let customBase = project(c, sandbox: ProjectSandbox(enabled: true), worktreeBase: scratch.path("control/trees"))

        let volume = try scratch.directory("volume/v")
        try scratch.directory("volume/v/.nucleic/worktrees")
        try scratch.directory("home")
        try scratch.link("home/code", to: scratch.path("volume"))
        let aboveEveryRoot = project(scratch.path("home/code/v"), sandbox: ProjectSandbox(enabled: true))

        let projects = [perSession, outerProject, inner, customBase, aboveEveryRoot]
        let snapshot = scratch.snapshot(projects)

        #expect(snapshot.agentWritableRoots.contains(target))
        #expect(snapshot.agentWritableRoots.contains(innerTarget))
        #expect(snapshot.agentWritableRoots.contains(treesTarget))
        #expect(snapshot.agentWritableRoots.contains(volume))
        for each in projects {
            for share in SessionController.vmShareRoots(for: each) {
                let source = try #require(realPathOf(share))
                #expect(snapshot.isInsideAgentWritableRoot(source), "\(each.name)")
            }
        }
        // The shared container's other mounts: the control base and the sessions root.
        #expect(snapshot.isInsideAgentWritableRoot(control))
        #expect(snapshot.isInsideAgentWritableRoot(sessions))
        // The projects behind a link below a root stay unrecorded; nothing is exempt.
        #expect(!snapshot.recordedCommonDirectories.contains(git(target)))
        #expect(!snapshot.recordedCommonDirectories.contains(git(innerTarget)))
        #expect(snapshot.recordedCommonDirectories.isSuperset(of: [git(outer), git(c), git(volume)]))
        #expect(snapshot.exemptCommonDirectories.isEmpty)
    }

    /// Review 2, M2: a never-sandboxed project whose folder is (or lies inside) the target of a sandboxed project's link is
    /// mounted by that project's container, so it loses the exemption, in `make` and through a merge.
    @Test func exemptionLostWhenTargetMountedThroughLink() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        try scratch.directory("control")
        let victim = try scratch.directory("outside/victim")
        let deeper = try scratch.directory("outside/area/repo")

        let before = scratch.snapshot([project(victim), project(deeper)])
        #expect(before.exemptCommonDirectories == [git(victim), git(deeper)])

        try scratch.link("control/b", to: victim)
        try scratch.link("control/c", to: scratch.path("outside/area"))
        let linkedToVictim = project(
            scratch.path("control/b"), sandbox: ProjectSandbox(enabled: true, perSessionContainers: true))
        let linkedAbove = project(
            scratch.path("control/c"), sandbox: ProjectSandbox(enabled: true, perSessionContainers: true))

        let snapshot = scratch.snapshot([project(victim), project(deeper), linkedToVictim, linkedAbove])
        #expect(snapshot.recordedCommonDirectories.isSuperset(of: [git(victim), git(deeper)]))
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(victim)))
        #expect(!snapshot.keepsRepositoryPrograms(commonDirectory: git(deeper)))
        #expect(snapshot.exemptCommonDirectories.isEmpty)

        let merged = before.merging(projects: [linkedToVictim, linkedAbove])
        #expect(merged.agentWritableRoots.contains(victim))
        #expect(merged.agentWritableRoots.contains(scratch.path("outside/area")))
        #expect(merged.exemptCommonDirectories.isEmpty)
    }

    /// Review 2, M2 with `merging`: a fully resolved form added once stays a root after the link is retargeted or removed.
    @Test func mergingNeverRemovesARoot() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        try scratch.directory("control")
        let first = try scratch.directory("targets/one")
        let second = try scratch.directory("targets/two")
        try scratch.link("control/b", to: first)
        let linked = project(scratch.path("control/b"), sandbox: ProjectSandbox(enabled: true, perSessionContainers: true))

        let old = scratch.snapshot([linked])
        #expect(old.agentWritableRoots.contains(first))

        try FileManager.default.removeItem(atPath: scratch.path("control/b"))
        try scratch.link("control/b", to: second)
        let retargeted = old.merging(projects: [linked])
        #expect(retargeted.agentWritableRoots.contains(first))
        #expect(retargeted.agentWritableRoots.contains(second))
        #expect(Set(retargeted.agentWritableRoots).isSuperset(of: old.agentWritableRoots))

        try FileManager.default.removeItem(atPath: scratch.path("control/b"))
        let gone = retargeted.merging(projects: [])
        #expect(Set(gone.agentWritableRoots).isSuperset(of: retargeted.agentWritableRoots))
    }

    /// Review 2, S2: below a sandboxed root, a link is refused even when the project's recorded path spells the root in
    /// another letter case (the walk used to see no root there and follow it).
    @Test(.enabled(if: temporaryVolumeIgnoresCase()))
    func caseVariantWalkRefusesLinkBelowRoot() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let s = try scratch.directory("code/S")
        let outside = try scratch.directory("outside/t")
        try scratch.link("code/S/l", to: outside)

        let snapshot = scratch.snapshot([project(s, sandbox: ProjectSandbox(enabled: true)), project(scratch.path("CODE/s/l"))])
        #expect(!snapshot.recordedCommonDirectories.contains(git(outside)))
        #expect(snapshot.recordedCommonDirectories.contains(git(s)))
        #expect(snapshot.exemptCommonDirectories.isEmpty)
    }

    @Test func mergingDropsARecordedRootReplacedByALink() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let root = try scratch.directory("control/a")
        let old = scratch.snapshot([project(root)])
        #expect(old.recordedCommonDirectories == [git(root)])

        try FileManager.default.removeItem(atPath: root)
        let elsewhere = try scratch.directory("elsewhere/a")
        try scratch.link("control/a", to: elsewhere)

        let merged = old.merging(projects: [])
        #expect(merged.recordedCommonDirectories.isEmpty)
        #expect(merged.exemptCommonDirectories.isEmpty)
    }

    @Test func makeOverTheUnionDropsWhatMergingKeepsBehindALink() throws {
        let scratch = try TypesScratch()
        defer { scratch.remove() }
        let target = try scratch.directory("outside/target")
        let code = try scratch.directory("code")
        try scratch.link("code/L", to: target)

        let linked = project(scratch.path("code/L"))
        let enclosing = project(code, sandbox: ProjectSandbox(enabled: true))
        let union = scratch.snapshot([linked, enclosing])
        #expect(union.recordedCommonDirectories == [git(code)])
        let merged = scratch.snapshot([linked]).merging(projects: [enclosing])
        #expect(merged.recordedCommonDirectories == [git(target), git(code)])
    }
}
#endif

// MARK: - Helpers (private to this file)

private func version(_ major: Int, _ minor: Int, _ patch: Int) -> HostGitVersion {
    HostGitVersion(major: major, minor: minor, patch: patch)
}

private func executable(_ version: HostGitVersion?) -> HostGitExecutable {
    HostGitExecutable(path: "/usr/bin/git", version: version)
}

private func git(_ root: String) -> String {
    root + "/.git"
}

private func project(
    _ root: String, sandbox: ProjectSandbox? = nil, worktreeBase: String? = nil, archived: Bool = false
) -> Project {
    Project(
        name: (root as NSString).lastPathComponent, rootPath: root, defaultBranch: "main",
        worktreeBase: worktreeBase, sandbox: sandbox, archivedAt: archived ? Date() : nil)
}

private extension HostGitRefusal {
    /// The case without its values, to count that every case is covered.
    var caseName: String {
        switch self {
        case .location: return "location"
        case .gitLFSMissing: return "gitLFSMissing"
        case .quarantined: return "quarantined"
        case .profileUnavailable: return "profileUnavailable"
        case .shallowWriteInProfile: return "shallowWriteInProfile"
        case .verbRefusedInProfile: return "verbRefusedInProfile"
        case .partialCloneWrite: return "partialCloneWrite"
        case .stashWithGitlink: return "stashWithGitlink"
        case .mergeWithGitlink: return "mergeWithGitlink"
        case .autostashPresent: return "autostashPresent"
        case .operationInProgress: return "operationInProgress"
        case .unknownExtension: return "unknownExtension"
        case .gitProtocolRemote: return "gitProtocolRemote"
        case .linkedFolder: return "linkedFolder"
        case .setupDestinationReplaced: return "setupDestinationReplaced"
        case .cloneAcrossVolumes: return "cloneAcrossVolumes"
        // Round 6h (H3-D167): the new case's arm, so the switch stays exhaustive.
        case .settingsChangeNotSaved: return "settingsChangeNotSaved"
        // Round 6h (W1, the capture limit): the new case's arm; its text is pinned in GitRunnerRoundSixHTests.
        case .outputTooLarge: return "outputTooLarge"
        }
    }
}

#if !os(Windows)
/// A fresh folder under the system temporary directory, by its real path (`/private/var/…` on macOS), with `control` and
/// `sessions` as the snapshot's control base and sessions root.
private struct TypesScratch {
    let base: String

    init() throws {
        let raw = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-hostgit-types-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: raw, withIntermediateDirectories: true)
        guard let resolved = realpath(raw, nil) else { throw CocoaError(.fileNoSuchFile) }
        base = String(cString: resolved)
        free(resolved)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: base)
    }

    func path(_ relative: String) -> String {
        base + "/" + relative
    }

    @discardableResult
    func directory(_ relative: String) throws -> String {
        let path = path(relative)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        return path
    }

    @discardableResult
    func link(_ relative: String, to destination: String) throws -> String {
        let path = path(relative)
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: destination)
        return path
    }

    /// `make` with `<base>/control` and `<base>/sessions`, which it creates.
    func snapshot(_ projects: [Project]) -> HostGitTrustSnapshot {
        try? FileManager.default.createDirectory(atPath: path("control"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(atPath: path("sessions"), withIntermediateDirectories: true)
        return HostGitTrustSnapshot.make(projects: projects, controlBase: path("control"), sessionsRoot: path("sessions"))
    }
}

/// `realpath(3)`; nil when the path does not resolve.
private func realPathOf(_ path: String) -> String? {
    guard let resolved = realpath(path, nil) else { return nil }
    defer { free(resolved) }
    return String(cString: resolved)
}

/// Whether the system temporary directory's volume ignores letter case (APFS and HFS+ in their default form do): a folder
/// made with one spelling is found under another. The letter-case tests of review 2's S2 run only there.
private func temporaryVolumeIgnoresCase() -> Bool {
    let probe = (NSTemporaryDirectory() as NSString).appendingPathComponent("nucleic-hostgit-case-\(UUID().uuidString)")
    guard (try? FileManager.default.createDirectory(atPath: probe + "-Aa", withIntermediateDirectories: true)) != nil else {
        return false
    }
    defer { try? FileManager.default.removeItem(atPath: probe + "-Aa") }
    return FileManager.default.fileExists(atPath: probe + "-aA")
}
#endif

#if DEBUG
/// Integration round 5a (assigned item b): the live owners' union is computed once per change of the owners (a publish,
/// a merge, an owner's deallocation) and served from a cache otherwise; every change invalidates it, so `current` always
/// equals the union of the owners alive at the read. In a long test process every hardened call re-unioned every live
/// owner before (the 4b full run: NvrsionPromotionSafetyTests 1,143 s against 166 s alone).
@Suite("Host git trust: the owners' union is cached until the owners change")
struct HostGitTrustUnionCacheTests {
    private final class Owner: Sendable {}

    private static func snapshot(_ roots: [String]) -> HostGitTrustSnapshot {
        HostGitTrustSnapshot(recordedCommonDirectories: [], agentWritableRoots: roots, exemptCommonDirectories: [])
    }

    private static var roots: [String] { HostGitTrust.current.agentWritableRoots }

    @Test func aPublicationAMergeAndADeallocationInvalidateTheCachedUnion() {
        let base = "/nucleic-tests-h5b-\(UUID().uuidString)"
        let a = Owner()
        let b = Owner()
        HostGitTrust.publish(Self.snapshot([base + "/a1"]), by: a)
        HostGitTrust.publish(Self.snapshot([base + "/b"]), by: b)
        #expect(Self.roots.contains(base + "/a1") && Self.roots.contains(base + "/b"))

        // Reads with no change in between are served from the cache (a few recomputations are tolerated: another
        // test's store may publish meanwhile; before this round every read computed the union).
        let computed = HostGitTrust.testUnionComputations
        for _ in 0..<200 { _ = HostGitTrust.current }
        #expect(HostGitTrust.testUnionComputations - computed < 10)

        // A publish invalidates it.
        HostGitTrust.publish(Self.snapshot([base + "/a2"]), by: a)
        #expect(Self.roots.contains(base + "/a2") && !Self.roots.contains(base + "/a1") && Self.roots.contains(base + "/b"))

        // A merge invalidates it.
        HostGitTrust.merge(projects: [], fixedRoots: [base + "/a3"], by: a)
        #expect(Self.roots.contains(base + "/a2") && Self.roots.contains(base + "/a3"))

        // An owner's deallocation invalidates it: its roots leave the union at the next read.
        do {
            let c = Owner()
            HostGitTrust.publish(Self.snapshot([base + "/c"]), by: c)
            #expect(Self.roots.contains(base + "/c"))
        }
        #expect(!Self.roots.contains(base + "/c"))
        #expect(Self.roots.contains(base + "/b"))
        withExtendedLifetime((a, b)) {}
    }
}
#endif

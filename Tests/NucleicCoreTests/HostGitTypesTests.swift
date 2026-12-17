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

    // MARK: Spawn policy (section 3.7, seam S3)

    // MARK: Values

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

    #if !os(Windows)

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

    // MARK: merging(projects:)

    #endif
}

#if !os(Windows)
/// These tests reach the snapshot's LOG2 line (`HostGitNotices.repositoryHash` and `HostGitNotices.log`, part C): run them
/// only after part C is written.
@Suite("Host git types: after part C")
struct HostGitTypesAfterPartCTests {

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

}
#endif

// MARK: - Helpers (private to this file)

private func version(_ major: Int, _ minor: Int, _ patch: Int) -> HostGitVersion {
    HostGitVersion(major: major, minor: minor, patch: patch)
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
        // Round SB1: the confinement's two refusals (their texts and kinds are pinned in HostGitConfinementTextTests).
        case .confinementUnavailable: return "confinementUnavailable"
        case .confinedWriteStoppedOutside: return "confinedWriteStoppedOutside"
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

#endif

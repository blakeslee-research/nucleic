import Foundation
@_spi(HostSafety) import HydrangeaHostSafety
import Observation

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Host git's notices and trust snapshot, as the store presents and publishes them (sections 3.2 and 3.10).
extension AppStore {
    /// Installs the notice sink (`[weak self]`, hops to the main actor). Called from `activateConflictArbitration()`.
    func activateHostGitNotices() {
        HostGitNotices.install(originSink: { [weak self] notice, origin in
            Task { @MainActor [weak self] in
                self?.presentHostGitNotice(notice, origin: origin)
            }
        })
    }

    /// Publishes `HostGitTrustSnapshot.make(projects:controlBase:sessionsRoot:)` for the current `projects`, as
    /// `HostGitTrust.publish(_:by: self)` (an `@MainActor` class is `Sendable`).
    ///
    /// Part J, as built: called synchronously by the `projects` `didSet`, it merges every project the store knows, the
    /// archived ones included, into the store's own snapshot (`HostGitTrust.merge(projects:by: self)`, which is `make` on
    /// the first call). A merge, not a replacing publish: while the store lives, no publish removes an agent-writable root
    /// or a recorded common directory, so a project removed, archived, moved or switched out of its sandbox keeps its
    /// roots while a container started for it may still run. `loadProjects()` assigns `projects` before
    /// `archivedProjects`, so one more merge follows on the main actor's next turn.
    ///
    /// Round 6d: every merge also carries the remembered roots (`hostGitRememberedRoots()`: deleted projects' roots and
    /// lane bases, loaded from the data root by the first merge, which is the first publish), as fixed roots. And the
    /// deferred second merge runs only when `archivedProjects` changed since the synchronous one (delta review 9 F6: it
    /// walks every project's root and base on the main actor; with the archived list unchanged it adds nothing the
    /// synchronous merge did not already hold, since a change of `projects` publishes by itself).
    func publishHostGitTrust() {
        let archivedAtMerge = archivedProjects
        let damagedBefore = hostGitRememberedRootsDamage
        mergeHostGitTrust()
        // Round 6e: the damaged remembered-roots state is shown again at the first change of the project list after its
        // first banner was dismissed (or replaced and then dismissed), never over a banner that is showing.
        if let damagedBefore, damagedBefore.posts == 1, lastError == nil {
            postHostGitRememberedRootsDamage()
        }
        Task { @MainActor [weak self] in
            guard let self, self.archivedProjects != archivedAtMerge else { return }
            self.mergeHostGitTrust()
        }
    }

    /// Round 6d (delta review 8 F7): a value the agent can influence (a branch, a ref, a URL, a remote) as an operand of
    /// git: refused when empty or when its first BYTE is `-` (`HostPathBytes.startsWithDash`), with the refusal
    /// `WorktreeManager`'s private `operand` throws (the same error and text; that helper is private to its file, so this
    /// is the store's own, by bytes, not a copy of it). Callers also pass `--end-of-options` where the verb takes it.
    nonisolated static func hostGitOperand(_ value: String) throws -> String {
        guard !value.isEmpty, !HostPathBytes.startsWithDash(value) else {
            throw GitError.commandFailed(
                command: "git", status: 128,
                stderr: "Nucleic didn't pass \u{201C}\(value)\u{201D} to git: a name that starts with \u{201C}-\u{201D} would be read as an option.")
        }
        return value
    }

    /// The sandbox fields of the project settings sheet (round 6e, review C-17): what the sheet starts with for a project
    /// (`init(project:)`, as `ProjectSettingsSheet.init` sets its state) and the value its Save builds from them
    /// (`sandbox(for:)`). The sheet builds its saved value through this, so the decision below is tested on the sheet's
    /// own builder.
    public struct ProjectSandboxSheetFields: Equatable, Sendable {
        public var enabled: Bool
        public var image: String
        public var idleMinutes: Int
        public var allowHostExec: Bool
        public var sshOverCloudflared: Bool

        public init(enabled: Bool, image: String, idleMinutes: Int, allowHostExec: Bool, sshOverCloudflared: Bool) {
            self.enabled = enabled
            self.image = image
            self.idleMinutes = idleMinutes
            self.allowHostExec = allowHostExec
            self.sshOverCloudflared = sshOverCloudflared
        }

        /// As the sheet initialises its fields from `project` (a project with no value reads as `ProjectSandbox()`; a
        /// Control project's toggle is on).
        public init(project: Project) {
            let sandbox = project.sandbox ?? ProjectSandbox()
            self.init(
                enabled: project.isNucleicControlled || sandbox.enabled, image: sandbox.image ?? "",
                idleMinutes: max(1, sandbox.idleTimeoutSeconds / 60), allowHostExec: sandbox.allowHostExec,
                sshOverCloudflared: sandbox.sshOverCloudflared)
        }

        /// The value Save builds from these fields for `project`, the project the sheet opened on: a Control project is
        /// enabled and carries no image; per-session containers are not settable in the sheet and keep the project's.
        public func sandbox(for project: Project) -> ProjectSandbox {
            let controlled = project.isNucleicControlled
            let trimmed = image.trimmingCharacters(in: .whitespacesAndNewlines)
            return ProjectSandbox(
                enabled: controlled || enabled,
                image: (controlled || trimmed.isEmpty) ? nil : trimmed,
                idleTimeoutSeconds: idleMinutes * 60,
                allowHostExec: allowHostExec,
                perSessionContainers: project.sandbox?.perSessionContainers ?? false,
                sshOverCloudflared: sshOverCloudflared)
        }
    }

    /// The sandbox value the project settings sheet stores when the user saves with the sandbox fields as `edited`
    /// (round 6d, honest-use review H1-5; round 6e, review C-3 and C-7). A stored value (even a disabled one) makes the
    /// project's folders agent-writable for Nucleic's git for good. The decision is taken against `current`, the store's
    /// project at the moment of saving (`projectsByID`), not the copy the sheet opened on (`opened`), which a peer's
    /// settings or another window may have overtaken:
    /// - `current` holds a value: it is never replaced by nil. Each field the user changed in the sheet (against what
    ///   the sheet started with for `opened`) replaces that field of the CURRENT value; a field left alone keeps the
    ///   current value's, so a stale sheet never writes back the fields it opened with over newer ones.
    /// - `current` holds none and is Nucleic Control: the edited value (as before; Control is never exempt anyway).
    /// - `current` holds none: the edited value only when a sandbox field was changed in the sheet; "SSH over
    ///   cloudflared" alone does not count while the sandbox stays off (it does nothing without a sandbox, C-7).
    ///   Otherwise nil, as stored.
    public nonisolated static func projectSandboxToStore(
        edited: ProjectSandbox, opened: Project, current: Project?
    ) -> ProjectSandbox? {
        let start = ProjectSandboxSheetFields(project: opened).sandbox(for: opened)
        let now = current ?? opened
        if var stored = now.sandbox {
            if edited.enabled != start.enabled { stored.enabled = edited.enabled }
            if edited.image != start.image { stored.image = edited.image }
            if edited.idleTimeoutSeconds != start.idleTimeoutSeconds {
                stored.idleTimeoutSeconds = edited.idleTimeoutSeconds
            }
            if edited.allowHostExec != start.allowHostExec { stored.allowHostExec = edited.allowHostExec }
            if edited.sshOverCloudflared != start.sshOverCloudflared {
                stored.sshOverCloudflared = edited.sshOverCloudflared
            }
            return stored
        }
        if now.isNucleicControlled { return edited }
        var compared = edited
        if !compared.enabled { compared.sshOverCloudflared = start.sshOverCloudflared }
        return compared == start ? nil : edited
    }

    // MARK: Remembered agent-writable roots (round 6d, delta review 9 F2 and F3)

    /// The roots this Mac keeps agent-writable for good: the roots of every deleted project that contributed roots, and
    /// the bases of lane checkouts this Mac followed or lent. Loaded once per store from
    /// `<dataRoot>/host-git/remembered-roots.json` (the first call is the first merge, so the first publication of the
    /// snapshot already holds them); cached after.
    func hostGitRememberedRoots() -> [String] {
        if let cached = hostGitRememberedRootsCache { return cached }
        let dataRoot = NucleicPaths.dataRoot
        let loaded = Self.loadHostGitRememberedRootsChecked(dataRoot: dataRoot)
        hostGitRememberedRootsCache = loaded.roots
        if loaded.damaged {
            // Round 6e (review C-11, the reviewer's rule): what a damaged file protected is unknown, so no project is
            // exempt for as long as a set-aside damaged file lies in the folder (or the folder is not one the app may
            // trust). The loader decides that at every launch; this store keeps it for the run (a stored property:
            // it goes with the store, C-9). The banner says so and names what to remove.
            hostGitRememberedRootsDamage = HostGitRememberedRootsDamage(
                folder: Self.hostGitRememberedRootsURL(dataRoot: dataRoot).deletingLastPathComponent().path,
                toRemove: loaded.setAside)
            postHostGitRememberedRootsDamage()
        }
        return loaded.roots
    }

    /// True for the run when this store's load found the remembered-roots file damaged (a set-aside damaged file in its
    /// folder, a file that would not read, or a folder the app may not trust); a write does not end it, only the user's
    /// removal of the set-aside file and a relaunch do.
    var hostGitRememberedRootsAreDamaged: Bool { hostGitRememberedRootsDamage != nil }

    /// The banner text of the damaged state while it lasts (nil otherwise), for a view that shows standing conditions.
    public var hostGitRememberedRootsDamagedNotice: String? {
        hostGitRememberedRootsDamage.map {
            HostGitNoticeTexts.rememberedRootsDamaged(folder: $0.folder, remove: $0.toRemove)
        }
    }

    /// Round 6e (wiring, interface worker E5): the folder the damaged state's notice names (the one holding the file to
    /// remove), as this store's load found it; nil while the state is not damaged. A view reveals this instead of
    /// deriving `<data root>/host-git` by hand.
    public var hostGitRememberedRootsDamagedFolder: URL? {
        hostGitRememberedRootsDamage.map { URL(fileURLWithPath: $0.folder, isDirectory: true) }
    }

    /// Shows the damaged state's banner (the generic error line: the app has no standing strip this file can use). Posted
    /// by the load (each launch), and once more at the first change of the project list after the first banner was
    /// dismissed (`publishHostGitTrust`), so a later error at launch cannot hide it for the whole run.
    private func postHostGitRememberedRootsDamage() {
        guard var damage = hostGitRememberedRootsDamage else { return }
        lastError = HostGitNoticeTexts.rememberedRootsDamaged(folder: damage.folder, remove: damage.toRemove)
        damage.posts += 1
        hostGitRememberedRootsDamage = damage
    }

    /// The text of a deletion (or move) refused because the remembered roots could not be made durable first. Round 6f
    /// (review RC-15, M43): the folder not being one Nucleic can trust is named as a cause too (the store refuses to write
    /// there; the damaged-state banner says so).
    nonisolated static func hostGitRememberRefusedText(projectName: String, moving: Bool) -> String {
        let name = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let subject = name.isEmpty ? "this project" : "\u{201C}\(name.prefix(80))\u{201D}"
        let verb = moving ? "move" : "remove"
        return "Nucleic didn't \(verb) \(subject): it couldn't first save, in its own data folder, that this project's "
            + "folders are ones agents can write (the disk may be full, that folder can't be written, or it isn't one "
            + "Nucleic can trust, which a banner then says). Nothing was changed. Try again; if it keeps failing, check "
            + "the free space and the permissions of Nucleic's data folder."
    }

    /// M46a (round 6g, review RD, RD6f-3; H3-D137 revised): git's list of the project's worktrees could not be read in the
    /// form the move checks, so the move stopped before anything was copied.
    nonisolated static func moveListingFailedText(projectName: String) -> String {
        "Nucleic didn't move \(hostGitMoveSubject(projectName)): it couldn't read git's list of the project's worktrees in "
            + "the form it checks, so it couldn't repair their links after the move. Nothing was moved."
    }

    /// M46b (round 6g, review RD, RD6f-2; H3-D137 revised): a chat's recorded worktree folder does not open as a plain
    /// folder (a link below a root, or something else in its place), so the move stopped before anything was copied.
    nonisolated static func moveWorktreeNotPlainText(projectName: String) -> String {
        "Nucleic didn't move \(hostGitMoveSubject(projectName)): one of its chats' worktree folders isn't a plain folder "
            + "Nucleic can open (a link, or something else in its place), so its link couldn't be repaired safely after "
            + "the move. Nothing was moved; check the project's worktree folders, then try again."
    }

    /// M44a (`reverted: false`) and M44b (`reverted: true`) (round 6g, review RD, RD6f-5; H3-D144): the move completed,
    /// but the project's record could not be confirmed at the new place, so the original was kept as well.
    nonisolated static func moveNotConfirmedText(newRoot: String, oldRoot: String, reverted: Bool) -> String {
        if reverted {
            return "Moved to \(newRoot), but a settings change saved during the move put the project's old place back, "
                + "and Nucleic couldn't set the new place again, so it kept the original at \(oldRoot) as well. The chats "
                + "use the new copy; don't delete either folder until the project shows its new place."
        }
        return "Moved to \(newRoot), but Nucleic couldn't read the project's record afterwards, so it kept the original at "
            + "\(oldRoot) as well. The chats use the new copy. Once the project shows its new place, you can delete the "
            + "original."
    }

    /// The project as M46a and M46b name it: “<name>” (trimmed, at most 60 characters: round 6i; 80 before), as M43 shows
    /// it; "this project" when nothing is left.
    /// Round 6i (T6h-21): the name escaped and bounded as the recovery list shows names (`GitRecoveryText.escaped(_:limit:
    /// 60)`: line breaks and tabs as one space, controls, format characters, the curly quotation marks and a backslash
    /// as `\u{XXXX}`, at most 60 code points, then `…`).
    nonisolated private static func hostGitMoveSubject(_ projectName: String) -> String {
        let name = projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "this project" : "\u{201C}\(GitRecoveryText.escaped(name, limit: 60))\u{201D}"
    }

    /// M44c (round 6h, H3-D165; review Z, Z6g-16): the move completed, but the project's row was removed while it moved,
    /// so the original was kept as well. Round 6i (M44c', T6h-5): the chats were rewritten to the new copy before this
    /// step, so the text no longer sends the user to trash "the folder you don't need".
    nonisolated static func moveRecordGoneText(newRoot: String, oldRoot: String) -> String {
        "Moved to \(newRoot), but the project was removed from Nucleic while it moved, so Nucleic kept the original at "
            + "\(oldRoot) as well. Any of its chats still listed use the new copy. Move a folder to the Trash only when "
            + "you no longer need its chats' work."
    }

    /// M44d (round 6h, H3-D165; review Z, Z6g-16): the move completed, but the project's row names a third place, so the
    /// original was kept and the row left as it is. Round 6i (M44d', T6h-5): names the copy the chats use.
    nonisolated static func moveRecordElsewhereText(newRoot: String, oldRoot: String) -> String {
        "Moved to \(newRoot), but the project's place was changed to another folder while it moved, so Nucleic kept the "
            + "original at \(oldRoot) as well and left the project's place as it is now. The project's chats use the new "
            + "copy at \(newRoot): don't move it to the Trash while you keep those chats. Check where the project points; "
            + "once you no longer need the original, move it to the Trash."
    }

    /// M46c (round 6h, H3-D165; review Z, Z6g-17): the move completed, but `count` recorded worktrees could not be
    /// relinked (their admin entry was not found, or the repair threw). Round 6i (M46c', T6h-19): the chats are named
    /// when the caller passes their titles (each bounded by `HostWriteTexts.boundedData(_:limit: 60)`, at most three, then
    /// " and N more"), and the last sentence says honestly that removing a chat removes its files. With no titles the
    /// count-only form. `count` below the number of titles counts as that number.
    nonisolated static func moveWorktreesNotRelinkedText(
        newRoot: String, count: Int, chatTitles: [String] = []
    ) -> String {
        let titles = chatTitles.map { "\u{201C}\(HostWriteTexts.boundedData($0, limit: 60))\u{201D}" }
        guard !titles.isEmpty else {
            if count == 1 {
                return "Moved to \(newRoot), but Nucleic couldn't relink one of its chats' worktrees to the moved project: "
                    + "git's record of it in the project's `.git` folder couldn't be found or read. That chat can't use git "
                    + "any more; its files are still in its worktree folder, and removing that chat in Nucleic removes "
                    + "them too."
            }
            return "Moved to \(newRoot), but Nucleic couldn't relink \(count) of its chats' worktrees to the moved project: "
                + "git's records of them in the project's `.git` folder couldn't be found or read. Those chats can't use "
                + "git any more; their files are still in their worktree folders, and removing those chats in Nucleic "
                + "removes them too."
        }
        let total = max(count, titles.count)
        if total == 1 {
            return "Moved to \(newRoot), but Nucleic couldn't relink the worktree of the chat \(titles[0]) to the moved "
                + "project: git's record of it in the project's `.git` folder couldn't be found or read. That chat can't "
                + "use git any more; its files are still in its worktree folder, and removing the chat in Nucleic removes "
                + "them too."
        }
        let shown = Array(titles.prefix(3))
        let more = total - shown.count
        // Round 6j (M46c'', T6i-12): with more chats than are named the shown titles are joined with commas only
        // ("“a”, “b”, “c” and 2 more"); with none more, "“a”, “b” and “c”" as before.
        let listed = more > 0 || shown.count == 1
            ? shown.joined(separator: ", ") : shown.dropLast().joined(separator: ", ") + " and " + (shown.last ?? "")
        let rest = more > 0 ? " and \(more) more" : ""
        return "Moved to \(newRoot), but Nucleic couldn't relink the worktrees of the chats \(listed)\(rest) to the moved "
            + "project: git's records of them in the project's `.git` folder couldn't be found or read. Those chats can't "
            + "use git any more; their files are still in their worktree folders, and removing a chat in Nucleic removes "
            + "its files too."
    }

    /// M70 (round 6i, H3-D185; Z6h-4): the move's teardown reported a container that did not stop, so the move stopped
    /// before the copy.
    nonisolated static func moveStoppedContainerRunningText(projectName: String) -> String {
        "Nucleic didn't move \(hostGitMoveSubject(projectName)): the sandbox of one of its chats, or of a project around "
            + "it, didn't stop when Nucleic asked, and it could still change the files while they are copied. Nothing was "
            + "copied or moved. Try again in a moment; if it keeps happening, restart Nucleic first."
    }

    /// M69 (round 6i, H3-D179; Z6h-1): the staged convert's one rename into Nucleic Control failed. `reason` is the app's
    /// own phrase (`convertDestinationTakenReason` for `EEXIST`, else `strerror`), shown as given.
    nonisolated static func convertIntoControlFailedText(projectName: String, reason: String) -> String {
        "Convert to Nucleic Control failed, and the original was left untouched: Nucleic couldn't move its copy of "
            + "\(hostGitMoveSubject(projectName)) into Nucleic Control (\(reason)). The copy Nucleic made in its own data "
            + "folder is removed now or at Nucleic's next start."
    }

    /// M69b (round 6j, T6i-9; H3-D212's sibling): the convert failed BEFORE anything was copied (the staging folder could
    /// not be prepared: the control base behind a link, the staging root inside an agent-writable root, and so on), so M69's
    /// "its copy ... is removed now" would be false. `reason` is the app's own phrase (`strerror` words), shown as given.
    nonisolated static func convertStagingFailedText(projectName: String, reason: String) -> String {
        "Nucleic didn't convert \(hostGitMoveSubject(projectName)) to Nucleic Control: it couldn't prepare its copy in its "
            + "own data folder (\(reason)). Nothing was copied, and the project stays where it is."
    }

    /// M69's `reason` for `EEXIST` (round 6i): a folder of that name appeared in Nucleic Control meanwhile.
    nonisolated static let convertDestinationTakenReason = "a folder of that name appeared in Nucleic Control meanwhile"

    /// M71 (round 6i, H3-D179; M39 family): the staging folder and the control base are on different disks.
    nonisolated static func convertStagingAcrossVolumesText(projectName: String) -> String {
        "Nucleic didn't convert \(hostGitMoveSubject(projectName)) to Nucleic Control: Nucleic makes the copy in its own "
            + "data folder first and moves it into Nucleic Control in one step, which works only when both are on the same "
            + "disk, and here Nucleic's data folder is on another disk than your home folder. Nothing was copied, and the "
            + "project stays where it is."
    }

    /// M88 (round 6i; T6h-25): the move completed but the original could not be removed. `reason` as the caller gives it
    /// (escaped by the caller when it comes from an error).
    nonisolated static func moveOriginalNotRemovedText(newRoot: String, oldRoot: String, reason: String) -> String {
        "Moved to \(newRoot), but the original at \(oldRoot) couldn't be removed: \(reason). Nucleic no longer uses it; "
            + "move it to the Trash when you no longer need it."
    }

    /// M78 (round 6i, T6h-9): the tooltip of a chat's Git menu. Public: the app target shows it.
    public nonisolated static let gitMenuHelp = "Merge this chat's work, open a pull request, or show its folder"

    /// M46d (round 6h, H3-D165; review Z, Z6g-17): the project folder itself did not open as a plain folder.
    nonisolated static func moveFolderNotPlainText(projectName: String) -> String {
        "Nucleic didn't move \(hostGitMoveSubject(projectName)): its folder couldn't be opened as a plain folder (it may "
            + "be a link, or something else may be in its place). Nothing was moved."
    }

    /// M55 (round 6h, H3-D165; audit AU-5): the destination lies inside an agent-writable root.
    nonisolated static func moveIntoAgentFolderText(projectName: String) -> String {
        "Nucleic didn't move \(hostGitMoveSubject(projectName)): the destination lies inside a folder agents can change, "
            + "and Nucleic copies a project there by path, which an agent could redirect. Choose a destination outside "
            + "the folders agents work in."
    }

    /// M53 (round 6h, H3-D164; review X, X6g-6): the clone's destination already exists. `destination` is the user's own
    /// choice, shown in curly quotation marks as given.
    nonisolated static func cloneDestinationExistsText(destination: String) -> String {
        "Can't clone: \u{201C}\(destination)\u{201D} already exists. If it is an empty folder that a clone which didn't "
            + "finish left behind, Nucleic removes it at its next start when it can confirm it made it; otherwise move it "
            + "to the Trash if you don't need it."
    }

    /// Round 6h (H3-D171 as decided by the supervisor: ask first, do not hide): the title of the confirmation the chat
    /// menu's "Open in Terminal" shows for a chat whose worktree lies inside an agent-writable root. Public: the app
    /// target shows it. It names Terminal on purpose (the one exception to rule H3-D159's "no terminal").
    public nonisolated static let hostGitOpenTerminalWarningTitle = "Open Terminal in this chat's folder?"

    /// Round 6h (H3-D171 as decided by the supervisor): the text of that confirmation.
    public nonisolated static let hostGitOpenTerminalWarningText = "The agent of this chat can change every file in this "
        + "folder, including the repository's git settings and hooks. A terminal whose prompt shows git information runs "
        + "git here with those settings as soon as it opens, and so does any git command you type; either can start "
        + "programs the agent chose, with your rights. Open it only if you need to, and don't run git in it."

    /// Round 6g (decision l, H3-D149): whether Nucleic's own git ignores the repository's own push URLs and URL rewrites
    /// for the project at `root`: the folder lies inside an agent-writable root of the current snapshot (non-exempt).
    /// Integration 6c (P-a) asked two spellings and fell back to the raw one when the walk failed (SP-S1). Round 6i
    /// (S-1(3), H3-D173): the ONE "is this folder agent-writable" question, `AgentWritableFolders.contains` (part K), which
    /// asks every spelling and fails towards "inside" when one cannot be made.
    public func hostGitIgnoresRepositoryRoutes(root: String) -> Bool {
        AgentWritableFolders.contains(root)
    }

    /// `project` as the trust snapshot must see it while the remembered roots are damaged: holding a sandbox value
    /// (a stored value, even a disabled one, is what makes a project's folders agent-writable and its repository not
    /// exempt: the snapshot's own rule), so that no project is exempt. Used only for the merge; never saved.
    nonisolated static func treatedAsSandboxed(_ project: Project) -> Project {
        guard project.sandbox == nil else { return project }
        var copy = project
        copy.sandbox = ProjectSandbox()
        return copy
    }

    /// Adds `roots` to the remembered set: first into the trust snapshot (a synchronous merge on the main actor, so they
    /// are roots before this returns), then into the file (so they are roots again after a relaunch). True when the set
    /// holding them is durable on disk (written and `fsync`ed, or already written earlier); false when the write failed:
    /// the snapshot holds the roots for this run either way, and the next call retries the write (round 6e, C-6: a
    /// caller about to drop the record that makes them roots, a project row, refuses when this is false). Idempotent and
    /// cheap for roots already held and saved (byte comparison, no file access). Entries inside another entry are not
    /// kept (C-10: the set does not grow by one entry per lane in a folder that is itself remembered). Runs on the main
    /// actor (the store's), as round 6d's write did; the `fsync`s add the disk's flush time to it.
    @discardableResult
    func rememberHostGitAgentWritableRoots(_ roots: [String]) -> Bool {
        let wasLoaded = hostGitRememberedRootsCache != nil
        var known = hostGitRememberedRoots()
        var added = false
        for root in roots where !root.isEmpty && !known.contains(where: { HostPathBytes.same($0, root) }) {
            known.append(root)
            added = true
        }
        guard added else {
            // Nothing new; a set loaded only now (no merge has carried it yet) is merged once, and a set an earlier write
            // failed to save is written again.
            if !wasLoaded { mergeHostGitTrust() }
            return hostGitRememberedRootsUnsaved ? persistHostGitRememberedRoots() : true
        }
        hostGitRememberedRootsCache = Self.prunedRememberedRoots(known)
        mergeHostGitTrust()
        return persistHostGitRememberedRoots()
    }

    /// Writes the cached set; on failure marks it unsaved (retried by the next `rememberHostGitAgentWritableRoots`).
    private func persistHostGitRememberedRoots() -> Bool {
        let known = hostGitRememberedRootsCache ?? []
        guard Self.storeHostGitRememberedRoots(known, dataRoot: NucleicPaths.dataRoot) else {
            hostGitRememberedRootsUnsaved = true
            HostGitNotices.log("hostgit.trust.remember failed=write count=\(known.count)", dedupeKey: "remember-write")
            return false
        }
        hostGitRememberedRootsUnsaved = false
        return true
    }

    /// `roots` without an entry that lies strictly inside another entry (whole components, by bytes), first spelling
    /// kept. Such an entry adds nothing: a folder inside a root is inside the root in the snapshot too.
    nonisolated static func prunedRememberedRoots(_ roots: [String]) -> [String] {
        roots.filter { root in
            !roots.contains { other in HostPathBytes.isStrictlyInside(root, root: other) }
        }
    }

    /// The roots a project contributes, for the remembered set when it is deleted: the root and worktree base as recorded
    /// (lexical, by bytes) and every root the snapshot builds for it alone (walked, fully resolved and file-system
    /// spellings), less those already inside the base roots (control base, sessions root).
    static func hostGitRootsToRemember(of project: Project) -> [String] {
        let controlBase = ProjectCloner.controlBase
        let sessionsRoot = NucleicPaths.storageLocations.sessions.path
        let base = HostGitTrustSnapshot.initial(controlBase: controlBase, sessionsRoot: sessionsRoot)
        let built = HostGitTrustSnapshot.make(
            projects: [project], controlBase: controlBase, sessionsRoot: sessionsRoot
        ).agentWritableRoots
        let recorded = [project.rootPath, project.resolvedWorktreeBase].compactMap { HostPathBytes.lexical($0) }
        var result: [String] = []
        for root in recorded + built where !base.isInsideAgentWritableRoot(root)
            && !result.contains(where: { HostPathBytes.same($0, root) })
        {
            result.append(root)
        }
        return result
    }

    /// Where the remembered roots are stored: one file in the app's own `host-git` area of the data root (the area the
    /// profile and index copies use, and which `dataRootExposed` already refuses to use when it lies in an
    /// agent-writable root).
    nonisolated static func hostGitRememberedRootsURL(dataRoot: URL) -> URL {
        dataRoot.appendingPathComponent("host-git", isDirectory: true)
            .appendingPathComponent("remembered-roots.json", isDirectory: false)
    }

    /// The stored set; empty when there is none or the file is damaged (`loadHostGitRememberedRootsChecked(dataRoot:)`
    /// tells those apart and is the one the store uses).
    nonisolated static func loadHostGitRememberedRoots(dataRoot: URL) -> [String] {
        loadHostGitRememberedRootsChecked(dataRoot: dataRoot).roots
    }

    /// The stored set, whether the state is damaged, and what the user must remove to end a damaged state (round 6d,
    /// delta review 9 F2; round 6e, review C-11 and the reviewer's rule on the damaged file). The folder is
    /// `<dataRoot>/host-git`, the file `remembered-roots.json` in it:
    /// - no folder, or no file and no set-aside damaged file: normal, nothing remembered (`[]`, not damaged, nothing
    ///   written, moved or noticed);
    /// - the folder is not a real directory (a link, a file), is not the user's, or others can write it (group or
    ///   other write bit): damaged; nothing is read, moved or written there and no file is named (the text names the
    ///   folder);
    /// - a file that is a regular file of the user's that others cannot write and that decodes: its roots;
    /// - a file of any other kind or owner, writable by others, unreadable, or that does not decode: moved aside in the
    ///   same folder to `remembered-roots.json.damaged-<yyyyMMdd-HHmmss>-<8 hex>` (a rename of the entry itself: nothing
    ///   is deleted, a link is moved, never followed), an empty valid file written in its place, damaged; when the move
    ///   fails the file stays and is itself what to remove;
    /// - in every case, a set-aside damaged file in the folder (`remembered-roots.json.damaged-*`) makes the state
    ///   damaged, whatever the file holds now (its roots are still returned): the state lasts until the user removes
    ///   that file (then the next launch is normal).
    /// The folder is opened once without following a link and checked through its descriptor; the file is judged, read,
    /// moved and replaced relative to that descriptor.
    nonisolated static func loadHostGitRememberedRootsChecked(
        dataRoot: URL
    ) -> (roots: [String], damaged: Bool, setAside: [String]) {
        let url = hostGitRememberedRootsURL(dataRoot: dataRoot)
        let folder = url.deletingLastPathComponent()
        let fileName = url.lastPathComponent
        #if os(Windows)
        guard FileManager.default.fileExists(atPath: folder.path) else { return ([], false, []) }
        var setAside = rememberedRootsSetAside(inFolder: folder.path)
        guard FileManager.default.fileExists(atPath: url.path) else { return ([], !setAside.isEmpty, setAside) }
        if let data = try? Data(contentsOf: url),
           let file = try? JSONDecoder().decode(HostGitRememberedRootsFile.self, from: data)
        {
            return (file.roots.filter { !$0.isEmpty }, !setAside.isEmpty, setAside)
        }
        let aside = damagedName()
        if (try? FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(aside))) != nil {
            setAside.append(aside)
            _ = storeHostGitRememberedRoots([], dataRoot: dataRoot)
        } else {
            setAside.append(fileName)
        }
        HostGitNotices.log("hostgit.trust.remember damaged=file", dedupeKey: "remember-damaged")
        return ([], true, setAside)
        #else
        let folderDescriptor: Int32
        do {
            folderDescriptor = try HostGitDescriptorFiles.openDirectory(folder.path, expected: nil)
        } catch let failure as SessionFileOpen.Failure where failure.code == ENOENT {
            return ([], false, [])
        } catch {
            HostGitNotices.log("hostgit.trust.remember damaged=folder", dedupeKey: "remember-damaged")
            return ([], true, [])
        }
        defer { HostGitDescriptorFiles.close(folderDescriptor) }
        // Round 6e (wiring, item 6): a folder of the user's whose mode lets the group or others write (made by an older
        // build or under a wide umask) is REPAIRED to 0700 through its descriptor, not declared damaged; damaged stays
        // for a folder that is not the user's or not a real directory (a link fails the open above).
        guard ownAndPrivateRepairing(folderDescriptor, kind: S_IFDIR, privateMode: 0o700) else {
            HostGitNotices.log("hostgit.trust.remember damaged=folder", dedupeKey: "remember-damaged")
            return ([], true, [])
        }
        var setAside = rememberedRootsSetAside(inFolder: folder.path)
        var fileInfo = stat()
        if fstatat(folderDescriptor, fileName, &fileInfo, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return ([], !setAside.isEmpty, setAside) }
            HostGitNotices.log("hostgit.trust.remember damaged=unreadable", dedupeKey: "remember-damaged")
            return ([], true, setAside + [fileName])
        }
        // Round 6e (wiring, item 6): the same for the file: a regular file of the user's with wider bits is narrowed to
        // 0600 through a descriptor opened without following a link (and checked to be the entry judged); a link, a
        // file of another kind or owner, or one that does not decode is still damaged.
        if fileModeRepaired(named: fileName, in: folderDescriptor, seen: fileInfo),
           let data = try? HostGitDescriptorFiles.readRegularFile(
               named: fileName, in: folderDescriptor, limit: rememberedRootsReadLimit),
           let file = try? JSONDecoder().decode(HostGitRememberedRootsFile.self, from: data)
        {
            return (file.roots.filter { !$0.isEmpty }, !setAside.isEmpty, setAside)
        }
        let aside = damagedName()
        let moved = renameat(folderDescriptor, fileName, folderDescriptor, aside) == 0
        if moved {
            setAside.append(aside)
            if let empty = try? JSONEncoder().encode(HostGitRememberedRootsFile(version: 1, roots: [])) {
                try? HostGitDescriptorFiles.replaceFile(named: fileName, in: folderDescriptor, contents: empty)
            }
            _ = fsync(folderDescriptor)
        } else {
            setAside.append(fileName)
        }
        HostGitNotices.log(
            "hostgit.trust.remember damaged=\(moved ? "moved-aside" : "kept")", dedupeKey: "remember-damaged")
        return ([], true, setAside)
        #endif
    }

    /// The largest remembered-roots file read (the set holds a handful of paths per deleted project): 16 MiB.
    nonisolated static let rememberedRootsReadLimit = 16 << 20

    /// The prefix of a set-aside damaged file's name.
    nonisolated static let rememberedRootsSetAsidePrefix = "remembered-roots.json.damaged-"

    /// The names of the set-aside damaged files in `folder` (by the bytes of their prefix), sorted. Listed by path after
    /// the folder was checked through its descriptor: a swap in between only changes which names are listed.
    nonisolated private static func rememberedRootsSetAside(inFolder folder: String) -> [String] {
        let prefix = Array(rememberedRootsSetAsidePrefix.utf8)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { Array($0.utf8).starts(with: prefix) }.sorted()
    }

    /// A fresh set-aside name: the prefix, `yyyyMMdd-HHmmss` (UTC) of now and 8 hexadecimal digits.
    nonisolated private static func damagedName() -> String {
        "\(rememberedRootsSetAsidePrefix)\(damagedStamp())-\(UUID().uuidString.prefix(8).lowercased())"
    }

    #if !os(Windows)
    /// An entry of `kind` (`S_IFDIR`, `S_IFREG`) owned by this process's user, which neither its group nor others may
    /// write.
    nonisolated private static func isOwnAndPrivate(_ info: stat, kind: mode_t) -> Bool {
        (info.st_mode & S_IFMT) == kind && info.st_uid == getuid() && (info.st_mode & 0o022) == 0
    }

    /// Round 6e (wiring, item 6): the entry open at `descriptor` is of `kind` and the user's; its permission bits are
    /// then set to exactly `privateMode` (0700 for the folder, 0600 for a file) through the descriptor (`fchmod`, never a
    /// path) whenever they differ: so the app's own folder and file are owner-only whatever the umask was when they were
    /// made, and one an older build left group-writable is repaired instead of being read as damaged. True when it is
    /// then of `kind`, the user's, and neither group- nor other-writable. Not the user's, or another kind: false, as before.
    nonisolated private static func ownAndPrivateRepairing(_ descriptor: Int32, kind: mode_t, privateMode: mode_t) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == kind, info.st_uid == getuid() else { return false }
        if (info.st_mode & 0o777) != privateMode {
            guard fchmod(descriptor, privateMode) == 0, fstat(descriptor, &info) == 0 else { return false }
        }
        return isOwnAndPrivate(info, kind: kind)
    }

    /// Round 6e (wiring, item 6): `name` in `folder`, which `seen` (`fstatat … AT_SYMLINK_NOFOLLOW`) found a regular file
    /// of the user's, made owner-only (0600) through a descriptor opened without following a link and checked to be that
    /// same entry (device and inode). False for any other kind or owner, or when it cannot be opened or was replaced.
    nonisolated private static func fileModeRepaired(named name: String, in folder: Int32, seen: stat) -> Bool {
        guard (seen.st_mode & S_IFMT) == S_IFREG, seen.st_uid == getuid() else { return false }
        if (seen.st_mode & 0o777) == 0o600 { return true }
        let descriptor = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | O_NOCTTY)
        guard descriptor >= 0 else { return false }
        defer { HostGitDescriptorFiles.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_dev == seen.st_dev, info.st_ino == seen.st_ino else { return false }
        return ownAndPrivateRepairing(descriptor, kind: S_IFREG, privateMode: 0o600)
    }
    #endif

    /// `yyyyMMdd-HHmmss` (UTC) of now, for the name of a moved-aside file and the marker.
    nonisolated private static func damagedStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: Date())
    }

    /// Writes the set durably (round 6e, review C-6/C-11): the data root opened (the user's own path: a link above it is
    /// followed), `host-git` below it opened without following a link (made 0700 when missing) and required to be a
    /// real directory of the user's that others cannot write; then a fresh temporary file created exclusively 0600 in
    /// it, written, `fsync`ed and renamed onto the name (`HostGitDescriptorFiles.replaceFile`, all relative to the
    /// folder's descriptor), then the folder `fsync`ed so the rename itself survives a power loss. JSON keeps each
    /// string's Unicode scalars exactly, so the bytes of every path come back as they were written. False on any failure
    /// (nothing is then replaced).
    nonisolated static func storeHostGitRememberedRoots(
        _ roots: [String], dataRoot: URL
    ) -> Bool {
        guard let data = try? JSONEncoder().encode(HostGitRememberedRootsFile(version: 1, roots: roots)) else {
            return false
        }
        let target = hostGitRememberedRootsURL(dataRoot: dataRoot)
        #if os(Windows)
        let folder = target.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(
                at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: target, options: .atomic)
            return true
        } catch {
            return false
        }
        #else
        guard (try? FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)) != nil else {
            return false
        }
        let rootDescriptor = open(dataRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard rootDescriptor >= 0 else { return false }
        defer { HostGitDescriptorFiles.close(rootDescriptor) }
        guard let folderDescriptor = try? HostGitDescriptorFiles.openOrCreateDirectory(
            named: target.deletingLastPathComponent().lastPathComponent, in: rootDescriptor, mode: 0o700)
        else { return false }
        defer { HostGitDescriptorFiles.close(folderDescriptor) }
        // Round 6e (wiring, item 6): 0700 set on the descriptor whatever the umask made of `mkdirat`'s mode, and a folder
        // of the user's left wider by an older build repaired; one not the user's, or not a real directory, refuses.
        guard ownAndPrivateRepairing(folderDescriptor, kind: S_IFDIR, privateMode: 0o700) else {
            return false
        }
        guard (try? HostGitDescriptorFiles.replaceFile(
            named: target.lastPathComponent, in: folderDescriptor, contents: data)) != nil
        else { return false }
        // `replaceFile` keeps the mode of the file it replaces; the new one is set to 0600 through its own descriptor.
        var written = stat()
        guard fstatat(folderDescriptor, target.lastPathComponent, &written, AT_SYMLINK_NOFOLLOW) == 0,
              fileModeRepaired(named: target.lastPathComponent, in: folderDescriptor, seen: written)
        else { return false }
        return fsync(folderDescriptor) == 0
        #endif
    }

    /// The anchor of a folder at or below `project`'s worktree base for the link-free check (round 6d, item 2's rule):
    /// the project root as registered when the base lies inside it, else the base itself.
    static func hostGitAnchor(forWorktreeBaseOf project: Project) -> String {
        guard let root = HostPathBytes.lexical(project.rootPath),
            let base = HostPathBytes.lexical(project.resolvedWorktreeBase),
            HostPathBytes.isInside(base, root: root)
        else { return project.resolvedWorktreeBase }
        return project.rootPath
    }

    /// Round 6d (delta review 9 F3), for the node's lane placement (`laneCheckoutPath`, `standbyStaging`): the folder
    /// that CONTAINS `path` (the lanes base `<base>/.lanes`, or the worktree base for a staged lane) must be reached from
    /// its anchor without a link below it; then it is remembered as an agent-writable root (in the snapshot before this
    /// returns, in the file after), since a peer's agent writes every lane below it. False (the caller returns what it
    /// returns when no local project holds the lane, so the node keeps the lane in its own folder) when the check fails;
    /// the refusal is logged with the linked-folder code. Idempotent and cheap for a base already remembered: one walk
    /// of the base's components and a byte comparison against the set.
    func hostGitAcceptLaneBase(containing path: String, of project: Project) -> Bool {
        guard let lexicalPath = HostPathBytes.lexical(path), let container = HostPathBytes.parent(lexicalPath),
            let checked = ScratchContainerMounts.checkedMountSource(
                container, anchor: Self.hostGitAnchor(forWorktreeBaseOf: project), trust: HostGitTrust.current)
        else {
            HostGitNotices.log(
                "hostgit.location.refused repo=\(HostGitNotices.repositoryHash(commonDirectory: project.rootPath)) "
                    + "verb=lane reason=linked-folder",
                dedupeKey: "lane-linked|\(project.id.rawValue)")
            return false
        }
        rememberHostGitAgentWritableRoots([container, checked])
        return true
    }

    /// Round 6d (delta review 9 F3), the lease grantor: the checkout `tree` the node hands the lease server, checked and
    /// remembered before the server mounts it read-write into a leased container or VM. The anchor is that of the local
    /// project whose worktree base holds the tree (its root, or a base outside the root); a tree in no project's base
    /// (the node's own folder) is anchored at its parent. The folder that contains the tree is remembered as an
    /// agent-writable root (snapshot first, then the file). The URL returned names exactly the checked path; nil (the
    /// server then mounts nothing: `checkoutUnavailable`) when the check fails or `URL.path` would not give back the
    /// checked bytes.
    func hostGitCheckedLeaseCheckout(_ tree: URL) -> URL? {
        guard let lexicalTree = HostPathBytes.lexical(tree.path), let container = HostPathBytes.parent(lexicalTree)
        else { return nil }
        let owner = (projects + archivedProjects)
            .filter { project in
                HostPathBytes.lexical(project.resolvedWorktreeBase).map {
                    HostPathBytes.isInside(lexicalTree, root: $0)
                } ?? false
            }
            .max { $0.resolvedWorktreeBase.utf8.count < $1.resolvedWorktreeBase.utf8.count }
        let anchor = owner.map { Self.hostGitAnchor(forWorktreeBaseOf: $0) } ?? container
        guard let checked = ScratchContainerMounts.checkedMountSource(
                lexicalTree, anchor: anchor, trust: HostGitTrust.current),
            let checkedContainer = HostPathBytes.parent(checked)
        else {
            HostGitNotices.log(
                "hostgit.location.refused repo=\(HostGitNotices.repositoryHash(commonDirectory: lexicalTree)) "
                    + "verb=lease reason=linked-folder",
                dedupeKey: nil)
            return nil
        }
        // Round 6e (review C-10): a tree in no project's base lies in the node's own folder of lanes
        // (`<node>/lanes/<id>/tree`): the folder that holds every such lane is remembered once, not one entry per lane
        // (the set prunes entries inside it). Never a folder with fewer than two components (`/`, `/x`).
        var remembered = [container, checkedContainer]
        if owner == nil,
           let lanes = HostPathBytes.parent(container), let checkedLanes = HostPathBytes.parent(checkedContainer),
           HostPathBytes.components(lanes, omittingEmpty: true).count >= 2,
           HostPathBytes.components(checkedLanes, omittingEmpty: true).count >= 2
        {
            remembered = [lanes, checkedLanes]
        }
        rememberHostGitAgentWritableRoots(remembered)
        let url = URL(fileURLWithPath: checked, isDirectory: true)
        guard HostPathBytes.same(url.path, checked) else { return nil }
        return url
    }

    /// Shows `notice` to the user (section 3.10).
    ///
    /// The error banner (H3-D19): the text of `hostGitNoticeText`, with the display name of the project whose recorded
    /// common directory is the notice's ("this repository" when no project's is; never found by a hash, H3-D119); then,
    /// after the message, the deep link to the chat whose worktree the notice names, when one does.
    ///
    /// Every notice is also kept in `hostGitNoticeHistory` (the last 20, with its time, text, chat and project, origin and
    /// repeat count), so it can be read after the bubble is gone. `origin` is who started the call that raised it
    /// (`HostGitCallOrigin`): a notice of a BACKGROUND call (a timer, a launch pass) is logged (one line, no path) and
    /// recorded, and does not set `lastError`: no red bubble over whatever the user is doing. A notice of a call the user
    /// started behaves as it always did.
    func presentHostGitNotice(_ notice: HostGitNotice) {
        presentHostGitNotice(notice, origin: .user)
    }

    func presentHostGitNotice(_ notice: HostGitNotice, origin: HostGitCallOrigin) {
        let project = notice.commonDirectory.flatMap { hostGitProject(commonDirectory: $0) }
        let text = Self.hostGitNoticeText(
            notice, projectName: project?.name ?? "", isNucleicControlled: project?.isNucleicControlled ?? false)
        let isBackground = origin == .background
        // The history's key is the de-duplication key's (`HostGitNotices.post`), so a repeat of the same cause updates
        // one row; a background notice and the same notice of a user's call are two rows.
        let key = HostGitNotices.noticeKey(notice) + (isBackground ? "\u{1F}background" : "")
        hostGitNoticeHistory.record(
            key: key, text: text, projectName: project?.name, isBackground: isBackground, at: now())
        if isBackground {
            HostGitNotices.log(
                "hostgit.notice.background kind=\(notice.kind.rawValue) verb=\(Self.hostGitLogPart(notice.verb)) "
                    + "reason=\(Self.hostGitLogPart(notice.detail ?? ""))",
                dedupeKey: nil)
        }
        // Round 6d: a notice that reports a repair (`indexRecovered`, M32) never replaces a banner already showing.
        if !isBackground, notice.kind.isLowPriority, lastError != nil { return }
        if !isBackground { lastError = text }
        guard let workTree = notice.workTree, !workTree.isEmpty else { return }
        let wanted = Self.hostGitPathSpellings(workTree)
        let projectID = project?.id
        Task { @MainActor [weak self] in
            guard let self else { return }
            let sessions: [Session]
            if let projectID {
                sessions = (try? await self.database.loadSessions(projectID: projectID)) ?? []
            } else {
                sessions = (try? await self.database.loadAllSessions()) ?? []
            }
            guard let match = sessions.first(where: { session in
                      guard let path = session.worktreePath, !path.isEmpty else { return false }
                      return !Self.hostGitPathSpellings(path).isDisjoint(with: wanted)
                  })
            else { return }
            self.hostGitNoticeHistory.attachChat(key: key, sessionID: match.id, title: match.title)
            guard !isBackground, self.lastError == text else { return }
            self.lastErrorSessionID = match.id
        }
    }

    /// A value for a host-git log line: 1 to 40 plain characters, else `-` for none and `?` for anything else.
    nonisolated private static func hostGitLogPart(_ text: String) -> String {
        guard !text.isEmpty else { return "-" }
        guard text.utf8.count <= 40, text.utf8.allSatisfy({ byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: return true
            default: return false
            }
        }) else { return "?" }
        return text
    }

    /// The banner text of `notice` (section 3.10), with `projectName` in place of `<repository>`. Pure.
    ///
    /// An empty `projectName` reads "this repository". `isNucleicControlled` false adds F3's sentence to M1, M3 and M5.
    /// Total: a kind it does not know gets a general sentence, and a detail code it does not know the kind's main text;
    /// never an empty text. No path, hash, URL or config value: of the notice it shows only redacted key names (at most
    /// five) and a remote or filter name of 1 to 40 plain characters; `verb` only selects among fixed wordings.
    nonisolated static func hostGitNoticeText(_ notice: HostGitNotice, projectName: String, isNucleicControlled: Bool) -> String {
        HostGitNoticeWording(projectName: projectName, isNucleicControlled: isNucleicControlled).text(notice)
    }

    /// The error line for a flow that sets a repository up (`init`, `clone`) when the runner refused it because the
    /// folder lies inside a folder agents can write and is not as Nucleic expects: the text of the notice the runner posts
    /// for that refusal (`verb` `init` or `clone`), not the worktree pointer text of `HostGitRefusal.description`, which
    /// speaks of a chat's worktree. Nil for any other error, which the caller shows as before. Pure.
    nonisolated static func hostGitSetupRefusalText(_ error: Error, verb: String) -> String? {
        guard let refusal = error as? HostGitRefusal else { return nil }
        // Round 6d: the set-up folder replaced while git ran (M31) has its own text, the refusal's description.
        if case .setupDestinationReplaced = refusal { return refusal.description }
        guard case .location = refusal else { return nil }
        return hostGitNoticeText(
            HostGitNotice(
                kind: .locationRefused, commonDirectory: nil, workTree: nil, redactedKeys: [],
                verb: verb == "clone" ? "clone" : "init", detail: nil),
            projectName: "", isNucleicControlled: true)
    }

    /// The key of `HydrangeaCore.GitRunner.searchEnvironmentAugmenter`'s output that hands the SDK the root of its
    /// app-owned git profiles (`HostGitSDKProfile.rootEnvironmentKey`, `package` in the SDK; section 3.12.7).
    nonisolated static let hostGitSDKProfileRootKey = "HYDRANGEA_HOSTGIT_PROFILE_ROOT"

    /// Section 3.12.7 (H3-D64): `<dataRoot>/host-git/sdk`, or "" (the SDK then refuses its profiled calls) when that
    /// folder lies inside an agent-writable root of `trust`: as written, below the data root's `realpath`, or by its own
    /// `realpath` when it exists. The app's own profile folders are refused the same way (`dataRootExposed`).
    nonisolated static func hostGitSDKProfileRoot(dataRoot: URL, trust: HostGitTrustSnapshot) -> String {
        let root = dataRoot.appendingPathComponent("host-git", isDirectory: true)
            .appendingPathComponent("sdk", isDirectory: true).path
        var spellings = [root]
        if let resolvedDataRoot = hostGitRealPath(dataRoot.path) {
            spellings.append(((resolvedDataRoot as NSString).appendingPathComponent("host-git") as NSString)
                .appendingPathComponent("sdk"))
        }
        if let resolvedRoot = hostGitRealPath(root) { spellings.append(resolvedRoot) }
        let exposed = spellings.contains(where: { trust.isInsideAgentWritableRoot($0) })
        return exposed ? "" : root
    }

    // MARK: - Private

    /// Every project this store knows, active and archived, merged into its trust snapshot, with the remembered roots as
    /// fixed roots (round 6d).
    private func mergeHostGitTrust() {
        let fixedRoots = hostGitRememberedRoots()  // first: a damaged file sets `hostGitRememberedRootsAreDamaged`
        var known = projects + archivedProjects
        // Round 6d, 6e: a damaged remembered-roots file means folders that were agent-writable may be back in the user's
        // trust unnoticed; no project is exempt while the damaged state lasts (the run, and every launch while a
        // set-aside damaged file remains).
        if hostGitRememberedRootsAreDamaged { known = known.map(Self.treatedAsSandboxed) }
        HostGitTrust.merge(projects: known, fixedRoots: fixedRoots, by: self)
    }

    /// The project, active or archived, whose recorded common directory is `commonDirectory`, in one of the spellings a
    /// location carries: the root as recorded, standardised, fully resolved, by `realpath`, or as the trust snapshot
    /// resolves it (links followed only above every agent-writable root).
    private func hostGitProject(commonDirectory: String) -> Project? {
        let known = projects + archivedProjects
        let wanted = Self.hostGitPathSpellings(commonDirectory)
        if let match = known.first(where: { project in
            let recorded = (project.rootPath as NSString).appendingPathComponent(".git")
            return !Self.hostGitPathSpellings(recorded).isDisjoint(with: wanted)
        }) {
            return match
        }
        let controlBase = ProjectCloner.controlBase
        let sessionsRoot = NucleicPaths.storageLocations.sessions.path
        return known.first { project in
            !HostGitTrustSnapshot.make(projects: [project], controlBase: controlBase, sessionsRoot: sessionsRoot)
                .recordedCommonDirectories.isDisjoint(with: wanted)
        }
    }

    /// `path` as given, standardised, with every link resolved (`GitWorktreeManager.canonical`), and by `realpath`
    /// (which keeps `/private` on macOS) when it resolves.
    nonisolated private static func hostGitPathSpellings(_ path: String) -> Set<String> {
        var spellings = Set([path, (path as NSString).standardizingPath, GitWorktreeManager.canonical(path)])
        if let resolved = hostGitRealPath(path) { spellings.insert(resolved) }
        return spellings
    }

    /// `realpath`; nil when the path does not resolve (and on Windows).
    nonisolated private static func hostGitRealPath(_ path: String) -> String? {
        #if os(Windows)
        return nil
        #else
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
        #endif
    }
}

/// The file of the remembered agent-writable roots (round 6d).
private struct HostGitRememberedRootsFile: Codable {
    var version: Int
    var roots: [String]
}

/// The damaged state of the remembered-roots file as a store's load found it (round 6e). Held by the store
/// (`AppStore.hostGitRememberedRootsDamage`), so it lasts for that store's run and goes with it (review C-9: the
/// process-wide set keyed by object identity that round 6d used is gone).
struct HostGitRememberedRootsDamage: Equatable, Sendable {
    /// The folder of the file (`<dataRoot>/host-git`).
    let folder: String
    /// The names in `folder` whose removal ends the state (set-aside damaged files, or the file itself when it could not
    /// be moved aside); empty when the folder itself is not one the app may trust.
    let toRemove: [String]
    /// How many times the banner was posted in this run.
    var posts = 0
}

/// Section 3.10's banner texts (part J). Fixed sentences; the only strings a text takes from a notice are redacted key
/// names and a remote or filter name of 1 to 40 plain characters.
private struct HostGitNoticeWording {
    /// “<name>”, or "this repository".
    let subject: String
    /// The same at the start of a sentence.
    let leadingSubject: String
    /// F3's sentence (M1, M3, M5) with its leading space. Round 6i (T6h-24): for every project, Nucleic Control included
    /// (its clones are as agent-writable as any sandboxed project's folder).
    let ownTools: String

    /// Round 6i (`isNucleicControlled` no longer changes any text, T6h-24; the parameter stays for the callers).
    init(projectName: String, isNucleicControlled: Bool) {
        if let name = Self.displayName(projectName) {
            subject = "“\(name)”"
            leadingSubject = subject
        } else {
            subject = "this repository"
            leadingSubject = "This repository"
        }
        // F3 (round 6h, RA-4): a warning without "terminal" (hooks need no setting, so checking settings is no way out).
        _ = isNucleicControlled
        ownTools = " Your own git tools would run programs that this repository's settings and hooks name, and agents can "
            + "change those; that includes a shell prompt that shows the git status of the folder it is in. Don't use "
            + "your own git in this repository."
    }

    func text(_ notice: HostGitNotice) -> String {
        // Round 6d (h3-6d-w0, "Read this first"): the new and corrected texts first; nil where this file's own stands.
        if let text = HostGitNoticeTexts.text(notice, subject: subject, ownTools: ownTools) { return text }
        let detail = notice.detail ?? ""
        // Round 6i (H3-D175): the hash that decides the agent route of M3's banners and M10's split-index banner.
        // Round 6j (H3-D188, S6i-1): with no common directory (every resolver failure) the route key of the notice's work
        // tree stands in for it: a folder outside every agent-writable folder gets no command.
        let repositoryHash = notice.commonDirectory.map { HostGitNotices.repositoryHash(commonDirectory: $0) }
            ?? notice.workTree.flatMap { HostGitRefusal.routeKey(forWorkTree: $0) }
        switch notice.kind.rawValue {
        case HostGitNotice.Kind.configRefused.rawValue: return configRefused(keys: notice.redactedKeys)
        case HostGitNotice.Kind.locationRefused.rawValue:
            return locationRefused(detail: detail, verb: notice.verb, repositoryHash: repositoryHash)
        case HostGitNotice.Kind.localRemote.rawValue: return localRemote(detail: detail)
        case HostGitNotice.Kind.identityChanged.rawValue: return identityChanged
        case HostGitNotice.Kind.lfsMissing.rawValue: return lfsMissing(detail: detail)
        case HostGitNotice.Kind.unsupportedLayout.rawValue: return unsupportedLayout
        case HostGitNotice.Kind.indexRefused.rawValue: return indexRefused(detail: detail, repositoryHash: repositoryHash)
        case HostGitNotice.Kind.profileUnavailable.rawValue: return profileUnavailable(detail: detail)
        case HostGitNotice.Kind.repositoryFilter.rawValue: return repositoryFilter(detail: detail)
        case HostGitNotice.Kind.excludesOutside.rawValue: return excludesOutside
        case HostGitNotice.Kind.partialClone.rawValue: return partialClone(verb: notice.verb)
        case HostGitNotice.Kind.stashGitlink.rawValue: return stashGitlink(verb: notice.verb)
        case HostGitNotice.Kind.mergeGitlink.rawValue: return mergeGitlink
        default: return general
        }
    }

    // MARK: The texts

    /// A kind this build does not know (new).
    private var general: String {
        "Nucleic didn't run git in \(subject): one of its checks for repositories that agents can change refused the "
            + "command, and this version of Nucleic has no text for that check. A newer version may say more."
    }

    /// M1 (landing 2's check; not built under the answer to question h, H3-D57).
    private func configRefused(keys: [String]) -> String {
        let named = Self.keyList(keys).map { " (\($0))" } ?? ""
        return "Nucleic paused git in \(subject): its git settings name programs that would run on your Mac\(named). "
            + "Agents can change these settings, so Nucleic doesn't run them. If you added them yourself, move them to "
            + "your global git config or remove them; Nucleic checks again on the next turn." + ownTools
    }

    /// M3 and its variant for a link in the git folder; for the two calls that set a repository up, new texts.
    ///
    /// The runner posts this kind for three refusals (a pointer that does not name the project's own git folder, a `.git`
    /// entry that is not a regular file or folder, something in the git folder Nucleic does not accept) and today with no
    /// detail code, so the text for no detail, or one this build does not know, is a sentence that is true for each of
    /// them. The precise sentences show when a poster passes the refusal's code (`pointer-mismatch`,
    /// `git-entry-not-regular`, `link-below-root`).
    /// Round 6i: M3's banners give the agent route of M3 (run in the project's own folder) through
    /// `HostGitRefusal.withAgentRoute` (H3-D175), without the old "Otherwise check …" sentence (T6h-8); F3 after it. The
    /// `init` banner (T6h-20) says that trashing `.git` removes the history, and asks the agent what put it there (T6h-8).
    private func locationRefused(detail: String, verb: String, repositoryHash: String?) -> String {
        let lead = HostGitRefusal.agentCommandLead
        let reason = " " + HostGitRefusal.agentSandboxReason
        // Round 6j (M3'', T6i-S3, measured): the repair run in the project's own folder finds a moved PROJECT folder and a
        // pointer that names another folder, not a chat folder that moved or was renamed: the user is told to move it back.
        let repair = "If you moved the project's folder yourself, or the chat's `.git` file was changed, ask the agent of "
            + "one of this project's chats, working in the project's own folder, \(lead)`git worktree repair`."
            + "\(reason) If you moved or renamed the chat's own folder, move it back where it was: that repair doesn't "
            + "find a chat folder that moved."
        switch verb {
        case "init":
            return "Nucleic didn't set up a git repository in this folder: it lies inside a folder agents can change "
                + "and isn't as Nucleic left it (a `.git` entry Nucleic didn't make, or a link on the way to it), so "
                + "git could take its settings from somewhere else. If you put it there yourself, move that `.git` entry "
                + "or link to the Trash (\(HostGitRefusal.finderShowHidden); Finder moves a link, not what it points to) "
                + "and try again; otherwise ask the agent of one of this project's chats what put it there. Moving a "
                + "`.git` folder to the Trash removes that repository's history from this folder (it stays in the Trash "
                + "until you empty it)."
        case "clone":
            return "Nucleic didn't clone into that folder: it lies inside a folder agents can change, and the "
                + "destination already exists or the way to it isn't made of plain folders. Choose a new destination "
                + "and try again."
        default:
            break
        }
        switch detail {
        case "pointer-mismatch":
            // Round 6j (T6i-15): the arms for `git-entry-not-regular` and `link-below-root` are gone: `HostGitNoticeTexts
            // .text` answers both codes first (its own M3 variants), so they were unreachable.
            let first = "Nucleic stopped running git in \(subject): this chat's worktree no longer points at the "
                + "project's own git folder, so its git settings could come from somewhere else."
            return HostGitRefusal.withAgentRoute(first + " " + repair, whatHappened: first, repositoryHash: repositoryHash)
                + ownTools
        default:
            let first = "Nucleic stopped running git in \(subject): either this chat's worktree no longer points at the "
                + "project's own git folder, or that git folder holds something Nucleic doesn't accept (a link, a "
                + "shared object store, or an unexpected file), so its git settings could come from somewhere else."
            return HostGitRefusal.withAgentRoute(first + " " + repair, whatHappened: first, repositoryHash: repositoryHash)
                + ownTools
        }
    }

    /// M4.
    private func localRemote(detail: String) -> String {
        let named = Self.plainName(detail).map { " (\($0))" } ?? ""
        return "Nucleic doesn't fetch from or push to a remote that is a folder on this Mac\(named): that folder's own git "
            + "settings and hooks would run. Use an https or ssh address for this remote."
    }

    /// M5 with the quarantine sentence, which always applies (owner answer d).
    /// Round 6i (M87b, T6h-8): the agent shows the settings (the user has no safe means to check them).
    private var identityChanged: String {
        "Git settings in \(subject) changed while Nucleic was running git, which is what an attempt to slip a program "
            + "past Nucleic's checks looks like. Ask the agent of one of this project's chats to show you the "
            + "repository's git settings. Nucleic has stopped running git in this repository until you restart it."
            + ownTools
    }

    /// M6, and its variant for an LFS server Nucleic doesn't contact (detail `endpoint`, 3.11).
    private func lfsMissing(detail: String) -> String {
        if detail == "endpoint" {
            return "This repository uses Git LFS, but its Git LFS server is not one Nucleic contacts (a folder on this "
                + "Mac). Nucleic didn't push, so the remote doesn't get files without their content. Give the "
                + "repository a Git LFS server with an https or ssh address, then try again."
        }
        return "This repository uses Git LFS, but Nucleic couldn't find git-lfs on this Mac. Nucleic didn't push, so "
            + "the remote doesn't get files without their content. Install git-lfs on this Mac, outside the folders "
            + "agents work in, and try again."
    }

    /// M8. Round 6k (RJ5-8, M8b'): "for this project's chats" (M8 is raised for every project with a stored sandbox, also
    /// one switched off, whose chats run on the Mac).
    private var unsupportedLayout: String {
        "\(leadingSubject) is a linked worktree or a submodule of another repository, or lies inside another "
            + "repository. Nucleic can't check its git folder, so it doesn't run git in it for this project's chats."
    }

    /// M10, its split-index variant, and (new) a held index.
    ///
    /// The index check runs for a commit, for setting changes aside, for carrying a chat's changes to a new one and for
    /// the other calls that stage through a copy of the index, and every poster says verb `commit`; so the text names none
    /// of them and says what is true for every sender.
    private func indexRefused(detail: String, repositoryHash: String?) -> String {
        switch detail {
        case "split-index":
            // Round 6i (H3-D175): the agent route through `withAgentRoute`.
            let first = "Nucleic didn't commit or save changes in \(subject): it uses a split index, which Nucleic can't "
                + "check."
            let rest = "Ask the agent of one of this project's chats "
                + "\(HostGitRefusal.agentCommandLead)`git update-index --no-split-index`. "
                + "\(HostGitRefusal.agentSandboxReason) Then try again."
            return HostGitRefusal.withAgentRoute(first + " " + rest, whatHappened: first, repositoryHash: repositoryHash)
        case "locked":
            return "Nucleic didn't commit or save changes in \(subject): another git command was using its git index. "
                + "Nothing was committed, saved or pushed. Try again in a moment."
        default:
            return "Nucleic didn't commit or save changes in \(subject): its git index lists a file outside the project "
                + "or is in a form Nucleic can't check, which agents can cause. Nothing was committed, saved or "
                + "pushed. Ask the agent of one of this project's chats to look at that index."
        }
    }

    /// M11 with the reason a `HostGitProfileFailure` code names (section 3.10's phrases), M11b for `excludes-outside`.
    private func profileUnavailable(detail: String) -> String {
        guard let failure = HostGitProfileFailure(rawValue: detail) else { return profileUnavailable(reason: nil) }
        switch failure {
        case .excludesOutsideRepository:
            return excludesOutside
        case .dataRootExposed:
            return profileUnavailable(reason: "Nucleic's data folder is inside a sandboxed folder")
        case .unreadableConfig:
            return profileUnavailable(reason: "the repository's git settings couldn't be read")
        case .unknownExtension:
            return profileUnavailable(reason: "the repository uses a git extension Nucleic doesn't know")
        case .buildFailed:
            return profileUnavailable(reason: "the copy couldn't be written; the disk may be full")
        case .unwritableEntry:
            return profileUnavailable(reason: "a git setting couldn't be copied safely")
        case .tooManyFilters:
            return profileUnavailable(reason: "the repository defines more than 16 git filters")
        // Round 6d: reached only if `HostGitNoticeTexts` ever stops answering for them (it does today): the refusal's
        // own sentences, so the two never drift apart.
        case .usersExcludesInsideRoot:
            return HostGitRefusal.usersExcludesInsideRootText(subject: subject)
        case .repositoryBusy:
            return profileUnavailable(reason: HostGitRefusal.reason(.repositoryBusy))
        // Round 6e (review A2, A2-7; applied by the wiring step): M35, the refusal's own text (as above, reached only if
        // `HostGitNoticeTexts` stops answering for them).
        case .usersExcludesFileForm, .usersAttributesFileForm:
            return HostGitRefusal.usersFileFormText(failure, subject: subject)
        }
    }

    private func profileUnavailable(reason: String?) -> String {
        let because = reason.map { " (\($0))" } ?? ""
        return "Nucleic paused git in \(subject): it couldn't prepare the private copy of git settings it runs git "
            + "with, so it didn't run git there\(because). Change counts, commits and new chats for this project are "
            + "paused until this is fixed."
    }

    /// M11b, in the corrected wording of `HostGitRefusal.description` (the file is outside the repository and not the
    /// user's own global one).
    private var excludesOutside: String {
        "Nucleic didn't commit in \(subject): its git settings take the list of ignored files (or file attributes) from "
            + "a file outside the repository that your global git config doesn't name. Agents can change that setting, "
            + "so Nucleic could commit files you meant to keep out. Move that file into the repository or name it in "
            + "your global git config. Change counts keep updating."
    }

    /// M12.
    private func repositoryFilter(detail: String) -> String {
        let named = Self.plainName(detail).map { " (\($0))" } ?? ""
        return "Nucleic didn't commit or save \(subject): some changed files use the repository's own git filter"
            + "\(named), and Nucleic doesn't run programs a repository's settings name, because agents can change "
            + "them. Ask the agent of one of this project's chats to commit those files. If you wrote "
            + "that filter yourself, define it in your global git config, and Nucleic runs it."
    }

    /// M13, with `<action>` by the refused verb.
    private func partialClone(verb: String) -> String {
        let action: String
        switch verb {
        case "checkout", "switch", "restore", "read-tree": action = "check out files"
        case "merge", "pull": action = "merge"
        case "rebase": action = "rebase"
        case "cherry-pick": action = "copy a commit"
        case "revert": action = "revert a commit"
        case "reset": action = "reset files"
        case "stash": action = "bring back set-aside changes"
        case "worktree": action = "start a new chat"
        default: action = "change files"
        }
        return "Nucleic didn't \(action) in \(subject): it is a partial clone, and the files it would need are fetched "
            + "from a remote Nucleic doesn't contact this way (a folder on this Mac, or one that needs this repository's "
            + "own network settings). Ask the agent of one of this project's chats to do it, or add a full clone (made "
            + "without `--filter`) as the project instead."
    }

    /// M14 for `stash push`. A `merge` or `pull` that reaches this kind (a poster of an earlier build; the merge gate now
    /// posts `mergeGitlink`) gets the merge sentence, never the stash sentence with another verb.
    private func stashGitlink(verb: String) -> String {
        if verb == "merge" || verb == "pull" { return mergeGitlink }
        return "Nucleic didn't merge into \(subject): the project folder has uncommitted changes, and setting them "
            + "aside in a repository with a submodule would run git inside the submodule with settings agents can "
            + "change. Ask the agent of one of this project's chats to commit those changes or set them aside, then "
            + "try again."
    }

    /// M14b: a merge or pull refused because the repository has submodules. The sentence of
    /// `HostGitRefusal.mergeWithGitlink`'s description, with the project's name.
    private var mergeGitlink: String {
        "Nucleic didn't merge in \(subject) because it has submodules. A merge would run each submodule's own git "
            + "settings on this Mac, and agents can change those. Updating by fast-forward still works. To merge, ask "
            + "the agent of one of this project's chats to do the merge."
    }

    // MARK: What a text takes from a notice

    /// The display name: control characters as spaces, trimmed, at most 80 characters; nil when nothing is left.
    private static func displayName(_ name: String) -> String? {
        var cleaned = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let control = scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029
            cleaned.append(control ? Unicode.Scalar(UInt8(0x20)) : scalar)
        }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > 80 ? String(trimmed.prefix(80)) + "…" : trimmed
    }

    /// A remote or filter name as a banner shows it: 1 to 40 ASCII letters, digits, `.`, `_` and `-`, not starting with
    /// `-` (the runner's own rule for what it posts); nil otherwise.
    private static func plainName(_ text: String) -> String? {
        guard !text.isEmpty, text.unicodeScalars.count <= 40, !text.hasPrefix("-") else { return nil }
        let plain = text.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: return true
            default: return false
            }
        }
        return plain ? text : nil
    }

    /// Section 3.10 (H3-D18): at most five key names, each redacted again (`HostGitNotices.redact(key:)` is idempotent)
    /// and cut at the first `=` (a key never carries its value), then "and N more"; a name holding anything but ASCII
    /// letters, digits, `.`, `-`, `_` and the redaction's `…` is not shown but counted. Nil when nothing is shown.
    private static func keyList(_ keys: [String]) -> String? {
        var shown: [String] = []
        var more = 0
        for key in keys {
            let redacted = HostGitNotices.redact(key: String(key.prefix { $0 != "=" }))
            let plain = !redacted.isEmpty && redacted.unicodeScalars.count <= 80
                && redacted.unicodeScalars.allSatisfy { scalar in
                    switch scalar.value {
                    case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x2D, 0x5F, 0x2026: return true
                    default: return false
                    }
                }
            if plain && shown.count < 5 {
                shown.append(redacted)
            } else {
                more += 1
            }
        }
        guard !shown.isEmpty else { return nil }
        return shown.joined(separator: ", ") + (more > 0 ? " and \(more) more" : "")
    }
}

// MARK: - The recent git notices

/// One row of the recent git notices: a host-git notice kept after its red bubble is gone.
package struct HostGitNoticeEntry: Identifiable, Equatable, Sendable {
    package let id: UUID
    /// The de-duplication key of the notice (`HostGitNotices.noticeKey`, with a suffix for a background one): a repeat of
    /// the same key updates this row.
    package let key: String
    /// When it was last raised.
    package var time: Date
    /// The text as it was (would be) shown in the bubble.
    package var text: String
    /// The project whose repository the notice names, when one is known.
    package let projectName: String?
    /// The chat whose folder the notice names, when one is known (found a moment after the notice arrives).
    package var chatTitle: String?
    package var sessionID: SessionID?
    /// True when the call that raised it was a background check (a timer, a launch pass), not an action of the user.
    package let isBackground: Bool
    /// How many times this key was raised (1 for a notice seen once).
    package var count: Int
    /// Not looked at yet (`HostGitNoticeHistory.markSeen`).
    package var unseen: Bool
}

/// The last 20 host-git notices of this run (in memory, not kept across launches), newest first, so a notice can be read
/// after its bubble has gone. The strip row and the list sheet read it (`HostGitNoticeList.swift`).
@MainActor
@Observable
package final class HostGitNoticeHistory {
    package static let capacity = 20

    /// Newest first.
    package private(set) var entries: [HostGitNoticeEntry] = []
    /// The list sheet is open (`RootView` presents it).
    package var listPresented = false

    /// How many notices were not looked at yet: the strip shows while this is above zero.
    package var unseenCount: Int { entries.reduce(0) { $0 + ($1.unseen ? 1 : 0) } }

    package init() {}

    /// Adds a notice, or, when `key` is already in the list, updates that row: the count goes up, the time and text are
    /// the new ones, and it moves to the top. Either way it is not looked at yet. The list keeps `capacity` rows.
    package func record(key: String, text: String, projectName: String?, isBackground: Bool, at time: Date) {
        if let index = entries.firstIndex(where: { $0.key == key }) {
            var row = entries.remove(at: index)
            row.count += 1
            row.time = time
            row.text = text
            row.unseen = true
            entries.insert(row, at: 0)
            return
        }
        entries.insert(
            HostGitNoticeEntry(
                id: UUID(), key: key, time: time, text: text, projectName: projectName, chatTitle: nil, sessionID: nil,
                isBackground: isBackground, count: 1, unseen: true),
            at: 0)
        if entries.count > Self.capacity { entries.removeLast(entries.count - Self.capacity) }
    }

    /// The chat found for the notice with `key`, if it is still in the list.
    package func attachChat(key: String, sessionID: SessionID, title: String) {
        guard let index = entries.firstIndex(where: { $0.key == key }) else { return }
        entries[index].sessionID = sessionID
        entries[index].chatTitle = title
    }

    /// "Done": every notice now there was looked at; the strip goes until a new one arrives.
    package func markSeen() {
        for index in entries.indices where entries[index].unseen { entries[index].unseen = false }
    }

    /// "Clear": empties the list.
    package func clear() {
        entries.removeAll()
    }
}

// H3 round 6f (W6, review RC-10): the project settings sheet writes back only what the user edited, merged into the
// project as it is at the moment of saving. `AppStore.projectToSave(edited:opened:current:)` is a pure function, so these
// tests run without a view or a store: an edited field wins; a field the sheet does not edit (or the user did not touch)
// keeps the CURRENT project's value even when the copy the sheet opened with differs (a peer's change, a move, an
// archive); the sandbox follows the existing store rule; nvrsion keeps the current trunk branch.
#if DEBUG && !os(Windows)
import Foundation
import Testing

@testable import NucleicCore

@Suite("H3 round 6f (W6): the settings sheet's save merges only the edited fields")
struct ProjectSettingsMergeRoundSixFTests {
    private func opened(root: String = "/rsf/settings/app") -> Project {
        Project(name: "rsf settings", rootPath: root, defaultBranch: "main")
    }

    /// The edit an untouched sheet builds for `project`.
    private func untouched(_ project: Project) -> ProjectSettingsEdit { ProjectSettingsEdit(opened: project) }

    private func overrideFor(_ id: String) -> ProjectMCPConfiguration {
        ProjectMCPConfiguration(overrides: [MCPServerOverride(serverID: id, enabled: true)])
    }

    // MARK: an edited field wins

    @Test func anEditedFieldWinsOverTheCurrentValue() {
        let start = opened()
        var current = start
        current.name = "renamed elsewhere"
        var edit = untouched(start)
        edit.defaultBranch = GitRef("develop")
        edit.autoShipBranch = GitRef("release")
        edit.suppressPushPRPrompt = true
        edit.resuscitationOptOut = true
        edit.mcp = overrideFor("mine")
        var fields = AppStore.ProjectSandboxSheetFields(project: start)
        fields.enabled = true
        fields.image = "my-image"
        edit.sandbox = fields.sandbox(for: start)

        let saved = AppStore.projectToSave(edited: edit, opened: start, current: current)
        #expect(saved.defaultBranch == GitRef("develop"))
        #expect(saved.autoShipBranch == GitRef("release"))
        #expect(saved.suppressPushPRPrompt)
        #expect(saved.resuscitationOptOut)
        #expect(saved.mcp == overrideFor("mine"))
        #expect(saved.sandbox?.enabled == true && saved.sandbox?.image == "my-image")
        // And what the sheet never edits is the current project's.
        #expect(saved.name == "renamed elsewhere")
        #expect(saved.id == start.id)
    }

    // MARK: a field the sheet did not edit keeps the current project's value

    // MARK: moved or archived while the sheet was open

    /// The sheet never edits the folder, the archive state or the project's other settings: a project moved or archived
    /// while the sheet was open keeps its new path and state, edit or no edit.
    @Test func aProjectMovedOrArchivedWhileOpenKeepsItsNewPathAndState() {
        let start = opened()
        var current = start
        current.rootPath = "/rsf/settings/moved-to"
        current.archivedAt = Date(timeIntervalSince1970: 1_700_000_000)
        current.worktreeBase = "/rsf/settings/worktrees"
        current.setupScript = "make setup"
        current.name = "moved and archived"

        let untouchedSave = AppStore.projectToSave(edited: untouched(start), opened: start, current: current)
        #expect(untouchedSave == current)

        var edit = untouched(start)
        edit.defaultBranch = GitRef("develop")
        let editedSave = AppStore.projectToSave(edited: edit, opened: start, current: current)
        #expect(editedSave.defaultBranch == GitRef("develop"))
        #expect(editedSave.rootPath == "/rsf/settings/moved-to")
        #expect(editedSave.archivedAt == current.archivedAt)
        #expect(editedSave.worktreeBase == current.worktreeBase && editedSave.setupScript == "make setup")
        #expect(editedSave.name == "moved and archived")
    }

    // MARK: the sandbox follows the store's rule

    // MARK: nvrsion

    private func controlledProject() -> Project {
        let root = (ProjectCloner.controlBase as NSString).appendingPathComponent("rsf-settings-merge")
        var project = Project(name: "rsf control", rootPath: root, defaultBranch: "main")
        project.nvrsion = ProjectNvrsion(
            enabled: true, trunkBranch: "nucleic/trunk", prelandHook: "make check", keepWarmIdleSeconds: 4)
        return project
    }

    // MARK: the sheet's builders and the opened form

}
#endif

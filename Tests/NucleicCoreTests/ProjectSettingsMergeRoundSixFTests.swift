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

    /// Only the field the user edited changes; every other field keeps the peer's value.
    @Test func onlyTheEditedFieldChanges() {
        let start = opened()
        var current = start
        current.defaultBranch = GitRef("peer-main")
        current.autoShipBranch = GitRef("peer-ship")
        current.resuscitationOptOut = true
        var edit = untouched(start)
        edit.suppressPushPRPrompt = true

        let saved = AppStore.projectToSave(edited: edit, opened: start, current: current)
        #expect(saved.suppressPushPRPrompt)
        #expect(saved.defaultBranch == GitRef("peer-main"))
        #expect(saved.autoShipBranch == GitRef("peer-ship"))
        #expect(saved.resuscitationOptOut)
    }

    // MARK: a field the sheet did not edit keeps the current project's value

    /// RC-10's proof: a peer changed settings while the sheet was open and the user saved without touching those fields;
    /// the save is exactly the current project. Fails when each field is written from the edit unconditionally (the stale
    /// copy's values overwrite the peer's): `ProjectSettingsMerge.swift`, `projectToSave`, `if edited.X != start.X` → no
    /// condition.
    @Test func untouchedFieldsKeepThePeersValues() {
        let start = opened()
        var current = start
        current.defaultBranch = GitRef("peer-main")
        current.autoShipBranch = GitRef(ShipDestination.pushToken)
        current.suppressPushPRPrompt = true
        current.resuscitationOptOut = true
        current.mcp = overrideFor("peer")
        // The peer switched the sandbox on while the sheet (opened with none) was open.
        current.sandbox = ProjectSandbox(enabled: true, image: "peer-image")

        let saved = AppStore.projectToSave(edited: untouched(start), opened: start, current: current)
        #expect(saved == current)
    }

    @Test func aProjectWithNothingEditedAndNothingChangedSavesUnchanged() {
        let start = opened()
        #expect(AppStore.projectToSave(edited: untouched(start), opened: start, current: start) == start)
        #expect(AppStore.projectToSave(edited: untouched(start), opened: start, current: start).sandbox == nil)
    }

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

    @Test func aProjectGoneFromTheStoreFallsBackToTheOpenedCopy() {
        let start = opened()
        var edit = untouched(start)
        edit.defaultBranch = GitRef("develop")
        let saved = AppStore.projectToSave(edited: edit, opened: start, current: nil)
        var expected = start
        expected.defaultBranch = GitRef("develop")
        #expect(saved == expected)
    }

    // MARK: the sandbox follows the store's rule

    @Test func theSandboxKeepsAPeersValueAndTakesOnlyTheEditedField() {
        let start = opened()
        var current = start
        current.sandbox = ProjectSandbox(enabled: true, image: "peer-image")
        var fields = AppStore.ProjectSandboxSheetFields(project: start)
        fields.idleMinutes += 5
        var edit = untouched(start)
        edit.sandbox = fields.sandbox(for: start)

        let saved = AppStore.projectToSave(edited: edit, opened: start, current: current)
        #expect(saved.sandbox?.enabled == true)
        #expect(saved.sandbox?.image == "peer-image")
        #expect(saved.sandbox?.idleTimeoutSeconds == fields.idleMinutes * 60)
    }

    // MARK: nvrsion

    private func controlledProject() -> Project {
        let root = (ProjectCloner.controlBase as NSString).appendingPathComponent("rsf-settings-merge")
        var project = Project(name: "rsf control", rootPath: root, defaultBranch: "main")
        project.nvrsion = ProjectNvrsion(
            enabled: true, trunkBranch: "nucleic/trunk", prelandHook: "make check", keepWarmIdleSeconds: 4)
        return project
    }

    @Test func nvrsionKeepsTheCurrentTrunkBranchAndTakesTheEditedChoice() throws {
        let start = controlledProject()
        try #require(start.isNucleicControlled)
        var current = start
        current.nvrsion?.trunkBranch = "peer/trunk"

        // Untouched: the current project's value, trunk included.
        #expect(AppStore.projectToSave(edited: untouched(start), opened: start, current: current).nvrsion
            == current.nvrsion)

        // The keep-warm window edited: the edit's window, the current trunk branch.
        var edit = untouched(start)
        edit.nvrsion?.keepWarmIdleSeconds = 9
        let edited = AppStore.projectToSave(edited: edit, opened: start, current: current).nvrsion
        #expect(edited?.keepWarmIdleSeconds == 9)
        #expect(edited?.trunkBranch == "peer/trunk")
        #expect(edited?.prelandHook == "make check")

        // Switched off: nil, as the sheet stores it.
        edit.nvrsion = nil
        #expect(AppStore.projectToSave(edited: edit, opened: start, current: current).nvrsion == nil)
    }

    // MARK: the sheet's builders and the opened form

    /// What an untouched sheet builds from a project's own values is `ProjectSettingsEdit(opened:)`, even for stored
    /// forms the sheet normalises: so an untouched Save never reads as an edit.
    @Test func theOpenedFormIsWhatAnUntouchedSheetBuilds() {
        var project = opened()
        // A stored autoship branch equal to the default branch shows in the box and is saved as nil.
        project.autoShipBranch = GitRef("main")
        // An empty override list is saved as nil.
        project.mcp = ProjectMCPConfiguration(overrides: [])
        let form = ProjectSettingsEdit(opened: project)
        #expect(form.autoShipBranch == nil)
        #expect(form.mcp == nil)

        // A push destination stays the reserved token.
        project.autoShipBranch = GitRef(ShipDestination.pushToken)
        #expect(ProjectSettingsEdit(opened: project).autoShipBranch == GitRef(ShipDestination.pushToken))

        // The sheet's own builders give the same answers for the fields the sheet starts with.
        #expect(ProjectSettingsEdit.autoShipBranch(push: true, text: "", defaultBranch: "main")
            == GitRef(ShipDestination.pushToken))
        #expect(ProjectSettingsEdit.autoShipBranch(push: false, text: "  main ", defaultBranch: "main") == nil)
        #expect(ProjectSettingsEdit.autoShipBranch(push: false, text: "", defaultBranch: "main") == nil)
        #expect(ProjectSettingsEdit.autoShipBranch(push: false, text: "release", defaultBranch: "main")
            == GitRef("release"))
        #expect(ProjectSettingsEdit.defaultBranch(text: "  dev ", fallback: "main") == GitRef("dev"))
        #expect(ProjectSettingsEdit.defaultBranch(text: "   ", fallback: "main") == GitRef("main"))
        #expect(ProjectSettingsEdit.mcp(overrides: []) == nil)
        #expect(ProjectSettingsEdit.nvrsion(
            controlled: false, enabled: true, trunkBranch: "t", prelandHook: "x", keepWarmIdleSeconds: 4) == nil)
        #expect(ProjectSettingsEdit.nvrsion(
            controlled: true, enabled: true, trunkBranch: "t", prelandHook: "  ", keepWarmIdleSeconds: 4)?
            .prelandHook == nil)
    }
}
#endif

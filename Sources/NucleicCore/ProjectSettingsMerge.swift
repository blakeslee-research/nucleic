import Foundation

/// The values the project settings sheet edits (H3 round 6f, review RC-10), in the form its Save builds them. The sheet
/// holds the copy of the project it was OPENED with; on Save it builds one of these from its fields and
/// ``AppStore/projectToSave(edited:opened:current:)`` writes into the project as it is at that moment only the fields
/// the user changed. Nothing the sheet does not edit (the folder, the archive state, the name, the worktree base, the
/// setup script, the Obsidian settings, the creation date, a stored sandbox value the user did not touch) is ever
/// written from the opened copy, which a move, an archive, a peer's settings or another window may have overtaken.
public struct ProjectSettingsEdit: Sendable, Equatable {
    public var defaultBranch: GitRef
    public var autoShipBranch: GitRef?
    public var suppressPushPRPrompt: Bool
    public var resuscitationOptOut: Bool
    public var mcp: ProjectMCPConfiguration?
    /// `AppStore.ProjectSandboxSheetFields(…).sandbox(for: opened)`.
    public var sandbox: ProjectSandbox
    /// The nvrsion choice (enabled, hook, keep-warm window); its `trunkBranch` is ignored when merging: the saved project
    /// keeps the trunk branch of the project as it is now.
    public var nvrsion: ProjectNvrsion?

    public init(
        defaultBranch: GitRef, autoShipBranch: GitRef?, suppressPushPRPrompt: Bool, resuscitationOptOut: Bool,
        mcp: ProjectMCPConfiguration?, sandbox: ProjectSandbox, nvrsion: ProjectNvrsion?
    ) {
        self.defaultBranch = defaultBranch
        self.autoShipBranch = autoShipBranch
        self.suppressPushPRPrompt = suppressPushPRPrompt
        self.resuscitationOptOut = resuscitationOptOut
        self.mcp = mcp
        self.sandbox = sandbox
        self.nvrsion = nvrsion
    }

    /// The values `project` holds, in the form `ProjectSettingsSheet.save()` builds them (an untouched sheet builds
    /// exactly this, so comparing an edit with it tells which fields the user changed).
    public init(opened project: Project) {
        let shipDestination = project.autoShipBranch.map { ShipDestination(stored: $0.value) }
        let defaultBranch = Self.defaultBranch(text: project.defaultBranch.value, fallback: project.defaultBranch)
        let nvrsion = project.nvrsion ?? ProjectNvrsion()
        self.init(
            defaultBranch: defaultBranch,
            autoShipBranch: Self.autoShipBranch(
                push: shipDestination?.isPush ?? false, text: shipDestination?.branch?.value ?? "",
                defaultBranch: defaultBranch),
            suppressPushPRPrompt: project.suppressPushPRPrompt,
            resuscitationOptOut: project.resuscitationOptOut,
            mcp: Self.mcp(overrides: project.mcp?.overrides ?? []),
            sandbox: AppStore.ProjectSandboxSheetFields(project: project).sandbox(for: project),
            nvrsion: Self.nvrsion(
                controlled: project.isNucleicControlled, enabled: nvrsion.enabled,
                trunkBranch: nvrsion.trunkBranch, prelandHook: nvrsion.prelandHook ?? "",
                keepWarmIdleSeconds: nvrsion.keepWarmIdleSeconds))
    }

    // MARK: The sheet's own builders (one place, so the sheet and `init(opened:)` cannot drift)

    /// The default branch for the text in the sheet's field: the text trimmed, or `fallback` when it is blank.
    public static func defaultBranch(text: String, fallback: GitRef) -> GitRef {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : GitRef(trimmed)
    }

    /// The stored autoship destination. Push wins over the branch box (which is disabled while it is on) and rides in the
    /// same field as its reserved token. Otherwise a blank box, or one equal to `defaultBranch`, means "use the project
    /// root repo": nil, so the resolution falls back to the default branch (and nested children to their parent).
    public static func autoShipBranch(push: Bool, text: String, defaultBranch: GitRef) -> GitRef? {
        if push { return GitRef(ShipDestination.pushToken) }
        let ship = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if ship.isEmpty || ship == defaultBranch.value { return nil }
        return GitRef(ship)
    }

    /// The stored MCP overrides: nil when there are none, so the model stays clean.
    public static func mcp(overrides: [MCPServerOverride]) -> ProjectMCPConfiguration? {
        overrides.isEmpty ? nil : ProjectMCPConfiguration(overrides: overrides)
    }

    /// The stored nvrsion value: only meaningful on a Control project with the mode on, nil otherwise (so the model stays
    /// clean). A blank hook is no hook.
    public static func nvrsion(
        controlled: Bool, enabled: Bool, trunkBranch: String, prelandHook: String, keepWarmIdleSeconds: Int
    ) -> ProjectNvrsion? {
        guard controlled, enabled else { return nil }
        let hook = prelandHook.trimmingCharacters(in: .whitespacesAndNewlines)
        return ProjectNvrsion(
            enabled: true, trunkBranch: trunkBranch, prelandHook: hook.isEmpty ? nil : hook,
            keepWarmIdleSeconds: keepWarmIdleSeconds)
    }

    /// Whether two nvrsion choices are the same one: everything but the trunk branch's name, which the sheet cannot edit.
    static func sameNvrsionChoice(_ lhs: ProjectNvrsion?, _ rhs: ProjectNvrsion?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (let a?, let b?):
            return a.enabled == b.enabled && a.prelandHook == b.prelandHook
                && a.keepWarmIdleSeconds == b.keepWarmIdleSeconds
        default: return false
        }
    }
}

extension AppStore {
    /// Round 6f (RC-10): the project to store when the settings sheet saves. It starts from `current ?? opened` (the
    /// project as it is now; `opened` only when it is gone) and replaces exactly the fields whose edited value differs
    /// from the value the sheet OPENED with (`ProjectSettingsEdit(opened: opened)`); every other field of the result,
    /// the folder, the archive state, the name and the rest included, is the current project's own. The sandbox goes
    /// through ``projectSandboxToStore(edited:opened:current:)`` (it never stores nil over a stored value, and creates
    /// one only when a sandbox field was changed); nvrsion keeps the current project's trunk branch.
    public nonisolated static func projectToSave(
        edited: ProjectSettingsEdit, opened: Project, current: Project?
    ) -> Project {
        let start = ProjectSettingsEdit(opened: opened)
        var result = current ?? opened
        if edited.defaultBranch != start.defaultBranch { result.defaultBranch = edited.defaultBranch }
        if edited.autoShipBranch != start.autoShipBranch { result.autoShipBranch = edited.autoShipBranch }
        if edited.suppressPushPRPrompt != start.suppressPushPRPrompt {
            result.suppressPushPRPrompt = edited.suppressPushPRPrompt
        }
        if edited.resuscitationOptOut != start.resuscitationOptOut {
            result.resuscitationOptOut = edited.resuscitationOptOut
        }
        if edited.mcp != start.mcp { result.mcp = edited.mcp }
        result.sandbox = projectSandboxToStore(edited: edited.sandbox, opened: opened, current: current)
        if !ProjectSettingsEdit.sameNvrsionChoice(edited.nvrsion, start.nvrsion) {
            if var chosen = edited.nvrsion {
                chosen.trunkBranch = result.nvrsion?.trunkBranch ?? chosen.trunkBranch
                result.nvrsion = chosen
            } else {
                result.nvrsion = nil
            }
        }
        return result
    }
}

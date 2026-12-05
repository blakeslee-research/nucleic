import Foundation
import HydrangeaProtocol

// H3 landing 1b, the origin pin (plan section 3.3): the app's state and API around `HostGitOriginPin`.
//
// Only the user sets a pin, on this Mac, by an action of their own: the clone, Publish to GitHub, the confirmation sheet,
// Convert to Nucleic Control (a source's own pin), and (from a paired device) the address that device's user had
// confirmed. Nothing here is reachable from the wire, MCP or the projection except `recordOriginPin` through
// `addClonedProject`'s peer path and `projectMatching`'s adoption of the address a seed or a paired device SENT.

/// Which view presents a request (F4). The Remotes card lives in Project Settings, itself a sheet, and macOS SwiftUI does not
/// present a second sheet from a view whose window already shows one, so a request that starts in the card is presented by
/// the settings sheet (as that sheet presents Move and Publish); every other request (the banner, an automatic action, a
/// chat's action) by the window. Exactly one presenter takes a request: each attaches its sheet to a binding that is
/// non-nil only for its own `presenter`.
public enum OriginPinPresenter: Sendable, Equatable {
    case window
    case projectSettings
}

/// What the sheet's field holds when it opens (F5): "Change…" opens with the CURRENT pin; the first confirmation of a project
/// without a pin and "Use the New Address…" open with the repository's address (a suggestion, never saved without the user).
public enum OriginPinPrefill: Sendable, Equatable {
    case repository
    case currentPin
}

/// The confirmation sheet's item (the view dismisses it by setting `AppStore.originPinRequest` to nil).
public struct OriginPinRequest: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let projectID: ProjectID
    /// nil when the sheet was opened from the Remotes card.
    public let action: HostGitOriginPinRequired.Action?
    public let proposal: OriginPinProposal
    /// The view that presents this request (and no other does).
    public let presenter: OriginPinPresenter
    /// What the field holds when the sheet opens (see `OriginPinPrefill`); may be empty.
    public let prefill: String
}

/// The one Git LFS address a project's `.lfsconfig` names (`lfs.url` only), as the sheet shows it and as the pin stores it.
/// The file's `lfs.pushurl` is never stored and never used (S1): the pin's two LFS addresses are both `url`. `url` is the
/// exact value `confirmOriginPin` stores, taken when the proposal was made; the file is never read again at the click.
public struct OriginPinLFSOffer: Sendable, Equatable {
    /// What is stored (no password, plain ASCII, an address the pin's own rules accept).
    let url: String
    /// Its shown form (the checkbox draws it with the host in bold).
    public let shown: String
    /// The file's `lfs.pushurl` exists and differs from its `lfs.url`: one extra line says Nucleic won't use it (M111).
    public let namesAnotherUploadServer: Bool
}

/// What the project's `.lfsconfig` says about a Git LFS server, as far as the sheet and the card can use it (A5).
public enum OriginPinLFSConfig: Sendable, Equatable {
    /// The file names no server.
    case none
    /// The file names one that can be offered (its whole shown form fits, `HostGitOriginPinRules.shownFormLimit`).
    case offer(OriginPinLFSOffer)
    /// The file names one that cannot be offered, with the reason text (M115 says why there is no checkbox).
    case unusable(reason: String)
}

/// What a confirmation does with the Git LFS address (B1). `none` stores none; `offer` stores the offer's address as both
/// Git LFS addresses; `keepStored` keeps what the project's pin stores now, untouched.
public enum OriginPinLFSChoice: Sendable, Equatable {
    case none
    case offer(OriginPinLFSOffer)
    case keepStored
}

/// B1: what the sheet shows for the Git LFS address, and what Return saves, decided from the proposal alone. "Change…" never
/// drops or alters a stored Git LFS address without an act of the user: the controls start from the current pin.
///
/// | stored | offer | the sheet shows | Return saves |
/// |---|---|---|---|
/// | none | none | nothing | none |
/// | none | O | the checkbox for O, unticked | none |
/// | O | O | the checkbox for O, ticked | O |
/// | S ≠ O | O | the checkbox for O, unticked, and "keep S", ticked | S |
/// | S | none | "keep S", ticked | S |
public struct OriginPinLFSControls: Sendable, Equatable {
    /// The checkbox for the file's server, when one can be offered.
    public let offer: OriginPinLFSOffer?
    public let offerTicked: Bool
    /// The shown form of the stored Git LFS address that the offer does not equal (the "keep" control), or nil.
    public let storedShown: String?
    public let keepTicked: Bool

    public init(proposal: OriginPinProposal) {
        let offer = proposal.lfsOffer
        let stored = proposal.current.flatMap { $0.lfsURL ?? $0.lfsPushURL }
        let equal: Bool = {
            guard let offer, let current = proposal.current, current.lfsURL == offer.url else { return false }
            return current.lfsPushURL == nil || current.lfsPushURL == offer.url
        }()
        self.offer = offer
        offerTicked = equal
        if let stored, !equal {
            storedShown = HostGitOriginPinRules.shownForm(stored)
            keepTicked = true
        } else {
            storedShown = nil
            keepTicked = false
        }
    }

    /// What Return saves for the two switches as the user left them.
    public func choice(offerOn: Bool, keepOn: Bool) -> OriginPinLFSChoice {
        if offerOn, let offer { return .offer(offer) }
        if keepOn, storedShown != nil { return .keepStored }
        return .none
    }
}

/// What the sheet and the card show: the repository's own remotes (shown forms), the address to prefill, and the notes.
public struct OriginPinProposal: Sendable, Equatable {
    /// The repository's own remotes, shown forms only.
    public let repositoryRemotes: [HostGitRepositoryRemote]
    /// The address to prefill (the repository's `origin`, else its first remote, without any password); never a raw URL
    /// that holds one.
    public let suggested: String?
    /// What was wrong with the repository's address as it stands (a password to remove, a kind Nucleic cannot use).
    public let suggestedProblem: HostGitPinnedURLProblem?
    /// The remote `suggested` (and `suggestedProblem`) came from: the sheet's "the repository names" line is built from
    /// this remote and from `suggested`, never from a separately chosen one (S2).
    public let suggestedRemote: HostGitRepositoryRemote?
    /// D-6: the Git LFS address the project's `.lfsconfig` names, or nil.
    public let lfsOffer: OriginPinLFSOffer?
    /// A5: the reason text when the file names a Git LFS server that cannot be offered (no checkbox; the sheet says why).
    public let lfsUnusableReason: String?
    /// D-4: the host the user's own rewrite rules send the address to, when it differs from the address's own.
    public let usersOwnRewriteHost: String?
    /// The pin as it is now, when editing.
    public let current: HostGitOriginPin?
}

@MainActor
extension AppStore {
    // MARK: - Asking

    /// Whether `project`'s repository lies where an agent can write (its folder is inside an agent-writable root): the
    /// projects the pin governs. Exempt projects keep the repository's own remotes. A project that stops being governed
    /// keeps its stored row (nothing deletes it); the pin is simply not applied while the project is not governed, and
    /// applies again if it becomes governed.
    public func originPinApplies(to project: Project) -> Bool {
        HostGitOriginPinRules.governs(root: project.rootPath)
    }

    func originPinApplies(toRoot root: String) -> Bool {
        HostGitOriginPinRules.governs(root: root)
    }

    /// The project's pinned address as the registry holds it (nil: none, or the project is exempt).
    public func originPin(for project: Project) -> HostGitOriginPin? {
        HostGitOriginPinRegistry.shared.pushPin(forProject: project.id)
    }

    /// The project whose folder is `root` (active or archived), by canonical spelling.
    func originPinProject(forRoot root: String) -> Project? {
        let wanted = GitWorktreeManager.canonical(root)
        return (projects + archivedProjects).first { GitWorktreeManager.canonical($0.rootPath) == wanted }
    }

    /// The project with `id`, active or archived (`projectsByID` is private to `AppStore.swift`).
    func originPinKnownProject(_ id: ProjectID) -> Project? {
        projects.first { $0.id == id } ?? archivedProjects.first { $0.id == id }
    }

    func originPinProjectID(forRoot root: String) -> ProjectID? {
        originPinProject(forRoot: root)?.id
    }

    /// The repository's own remotes at `root`, as shown data (the Remotes card lists them greyed, M103).
    public func repositoryRemotes(root: String) async -> [HostGitRepositoryRemote] {
        await HostGitReadRepository.repositoryRemotes(root: root, trust: HostGitTrust.current)
    }

    /// F10: whether the project's `.lfsconfig` names a Git LFS address (the card says so when the pin stores none).
    public func lfsConfigNamesServer(for project: Project) -> Bool {
        HostGitLFS.lfsConfigServer(workTree: project.rootPath) != nil
    }

    /// F12: the name of the device a peer pin came from, when it is known; nil otherwise (the card then says "another of
    /// your devices").
    public func originPinSourceDeviceName(_ pin: HostGitOriginPin) -> String? {
        guard let id = pin.sourceDeviceID, !id.isEmpty else { return nil }
        let label = meshHostLabel(id)
        return label.isEmpty || label == String(id.prefix(8)) ? nil : label
    }

    /// The pin a call site needs: nil for an exempt project (the call site keeps today's path); throws
    /// `HostGitOriginPinRequired` (and logs `hostgit.pin.required`) for a project with no pin.
    func requireOriginPin(for project: Project, action: HostGitOriginPinRequired.Action) throws -> HostGitOriginPin? {
        do {
            return try HostGitOriginPinRules.requiredPin(for: project, action: action)
        } catch let required as HostGitOriginPinRequired {
            logPinRequired(required)
            throw required
        }
    }

    // MARK: - The sheet

    /// What the sheet shows for `project`. Reads the repository's settings as data (the profile's shown remotes) and its
    /// `.lfsconfig`; changes nothing, and never saves the proposal as the pin.
    public func originPinProposal(for project: Project) async -> OriginPinProposal {
        let remotes = await repositoryRemotes(root: project.rootPath)
        // The remote is chosen by its PLAIN name (`name` is the quoted display form) and the suggestion, its problem and
        // the line the sheet draws all come from this one remote.
        let chosen = remotes.first { $0.isNamedOrigin } ?? remotes.first
        let current = originPin(for: project)
        let basis = chosen?.suggestable ?? current?.fetchURL
        let rewrite = await usersOwnRewriteHost(for: basis)
        let lfs = lfsConfig(for: project)
        var offer: OriginPinLFSOffer?
        var unusable: String?
        switch lfs {
        case .none: break
        case .offer(let value): offer = value
        case .unusable(let reason): unusable = reason
        }
        return OriginPinProposal(
            repositoryRemotes: remotes, suggested: chosen?.suggestable, suggestedProblem: chosen?.suggestProblem,
            suggestedRemote: chosen, lfsOffer: offer, lfsUnusableReason: unusable, usersOwnRewriteHost: rewrite,
            current: current)
    }

    /// S1, A5: what `.lfsconfig` says about a Git LFS server. The ONE address it names (`lfs.url`, password dropped,
    /// passing the pin's own address rules) is offered only when its whole shown form fits what the sheet draws without
    /// cutting (`HostGitOriginPinRules.shownFormFits`); otherwise no offer, and the reason. `lfs.pushurl` is read only to
    /// say that the file also names a different upload server; its value is never kept.
    public func lfsConfig(for project: Project) -> OriginPinLFSConfig {
        guard let server = HostGitLFS.lfsConfigServer(workTree: project.rootPath) else { return .none }
        var url = HostGitOriginPinRules.normalized(server.url)
        if let problem = HostGitOriginPinRules.problem(with: url) {
            guard problem == .carriesPassword, let stripped = HostGitOriginPinRules.withoutPassword(url) else {
                return .unusable(reason: HostGitNoticeTexts.pinProblem(problem))
            }
            url = stripped
        }
        if let problem = HostGitOriginPinRules.problem(with: url) {
            return .unusable(reason: HostGitNoticeTexts.pinProblem(problem))
        }
        guard HostGitOriginPinRules.shownFormFits(url) else {
            return .unusable(reason: HostGitNoticeTexts.pinLFSTooLong)
        }
        let other = server.pushURL.map { $0 != server.url } ?? false
        return .offer(OriginPinLFSOffer(url: url, shown: HostGitOriginPinRules.shownForm(url), namesAnotherUploadServer: other))
    }

    /// Opens the confirmation sheet for `project` (`action` nil: from the card). `prefill` says what the field holds
    /// (F5), `presenter` which view shows it (F4).
    public func presentOriginPinSheet(
        for project: Project, action: HostGitOriginPinRequired.Action?, prefill: OriginPinPrefill = .repository,
        presenter: OriginPinPresenter = .window
    ) async {
        // B3: a request for the settings sheet is made only while that project's settings sheet is on screen, and checked
        // again after the proposal was read (the user may have closed it meanwhile): otherwise nobody can show it and it
        // would stay to pop up the next time Settings opens.
        if presenter == .projectSettings, originPinSettingsSheets[project.id] == nil { return }
        let proposal = await originPinProposal(for: project)
        if presenter == .projectSettings, originPinSettingsSheets[project.id] == nil { return }
        let field: String
        switch prefill {
        case .currentPin: field = proposal.current?.fetchURL ?? proposal.suggested ?? ""
        case .repository: field = proposal.suggested ?? ""
        }
        originPinRequest = OriginPinRequest(
            id: UUID(), projectID: project.id, action: action, proposal: proposal, presenter: presenter, prefill: field)
    }

    /// B3: the project's Project Settings sheet is on screen (counted; it may be up more than once while views are rebuilt).
    public func projectSettingsSheetAppeared(_ projectID: ProjectID) {
        originPinSettingsSheets[projectID, default: 0] += 1
    }

    /// B3: the project's Project Settings sheet went away. A `.projectSettings` request for it that nobody can show any more
    /// is dropped with it.
    public func projectSettingsSheetDisappeared(_ projectID: ProjectID) {
        let left = (originPinSettingsSheets[projectID] ?? 0) - 1
        if left > 0 {
            originPinSettingsSheets[projectID] = left
            return
        }
        originPinSettingsSheets[projectID] = nil
        if let request = originPinRequest, request.presenter == .projectSettings, request.projectID == projectID {
            originPinRequest = nil
        }
    }

    /// The user's confirmation: validates `address` (a path, `file://`, `git://`, a helper, a query or fragment, a
    /// password or a non-plain character is refused with its text in `lastError`), saves it as the project's pin (source
    /// `confirmed`, or `edited` when one existed), refreshes the registry, clears the held-back banner and runs the ship
    /// check again for the chats that were waiting (the registry update does both, B2). `lfsOffer` is the offer the sheet
    /// showed (from its proposal): when it is given, its exact `url` is stored as both Git LFS addresses; `.lfsconfig` is never
    /// read here; nil stores none (an explicit choice: use `lfs:` with `.keepStored` to keep what the pin stores). Called by the
    /// sheet only: never by the wire, MCP or the projection.
    public func confirmOriginPin(projectID: ProjectID, address: String, lfsOffer: OriginPinLFSOffer?) async -> Bool {
        await confirmOriginPin(projectID: projectID, address: address, lfs: lfsOffer.map { .offer($0) } ?? .none)
    }

    /// `confirmOriginPin` with the Git LFS choice the sheet's controls came to (B1, `OriginPinLFSControls`): `.keepStored`
    /// keeps both Git LFS addresses the pin stores now, `.offer` stores the offer's, `.none` stores none.
    public func confirmOriginPin(projectID: ProjectID, address: String, lfs: OriginPinLFSChoice) async -> Bool {
        guard let project = originPinKnownProject(projectID), originPinApplies(to: project) else {
            setPinMessage("This project's address doesn't need confirming.")
            return false
        }
        let trimmed = HostGitOriginPinRules.normalized(address.trimmingCharacters(in: .whitespacesAndNewlines))
        if let problem = HostGitOriginPinRules.problem(with: trimmed) {
            setPinMessage(HostGitNoticeTexts.pinProblem(
                problem, withoutPassword: problem == .carriesPassword ? HostGitOriginPinRules.withoutPassword(trimmed) : nil))
            return false
        }
        let existing = originPin(for: project)
        var storedLFS: String?
        var storedLFSPush: String?
        switch lfs {
        case .none:
            break
        case .offer(let offer):
            // The LFS address passes the pin's own rules as well (S4, S5).
            if let problem = HostGitOriginPinRules.problem(with: offer.url) {
                setPinMessage(HostGitNoticeTexts.pinProblem(problem))
                return false
            }
            storedLFS = offer.url
            storedLFSPush = offer.url
        case .keepStored:
            storedLFS = existing?.lfsURL
            storedLFSPush = existing?.lfsPushURL
        }
        guard await recordOriginPin(
            projectID: projectID, address: trimmed, source: existing == nil ? .confirmed : .edited,
            sourceDeviceID: nil, lfsURL: storedLFS, lfsPushURL: storedLFSPush) != nil
        else { return false }
        if originPinRequest?.projectID == projectID { originPinRequest = nil }
        clearPinMessage()
        return true
    }

    /// An action that needs a pin found none: a manual action opens the sheet at once and says why (when a sheet is already
    /// up for another presenter the banner still stands, as a way back); an automatic one (autoship at a turn's end, the
    /// resuscitation fallback, the tunnel host) posts the banner state. Never retries by itself.
    func noteOriginPinRequired(
        _ required: HostGitOriginPinRequired, manual: Bool, presenter: OriginPinPresenter = .window
    ) async {
        logPinRequired(required)
        guard let project = originPinKnownProject(required.projectID) else { return }
        if manual {
            setPinMessage(originPinRequiredText(required))
            // The sheet goes to its own presenter; a window-presented one can find another sheet already up (a chat's own
            // sheet), so the banner stands too until an address is confirmed. A settings-presented one cannot.
            if presenter == .window { originPinNotices[required.projectID] = required.action }
            await presentOriginPinSheet(for: project, action: required.action, prefill: .repository, presenter: presenter)
        } else {
            originPinNotices[required.projectID] = required.action
        }
    }

    /// F6: the resuscitation fallback restored nothing for a project the pin governs that has no pin: the banner (action
    /// `restore`) says that confirming the address would. Nothing when the project has a pin or is not governed.
    func noteRestoreNeedsPin(root: String) async {
        guard let project = originPinProject(forRoot: root), originPinApplies(to: project),
              originPin(for: project) == nil
        else { return }
        await noteOriginPinRequired(HostGitOriginPinRequired(projectID: project.id, action: .restore), manual: false)
    }

    /// M101 for `required`.
    func originPinRequiredText(_ required: HostGitOriginPinRequired) -> String {
        HostGitNoticeTexts.pinRequired(
            project: originPinKnownProject(required.projectID)?.name ?? "", action: required.action)
    }

    /// F12: puts `text` into `lastError` as this feature's own message (so only it is cleared again).
    func setPinMessage(_ text: String) {
        lastError = text
        originPinLastMessage = text
    }

    /// F12 (for the sheet): this feature's own message, taken off `lastError` (so the bubble does not repeat what the sheet
    /// shows under its field); nil, and `lastError` left alone, when it holds anything else.
    public func takeOriginPinMessage() -> String? {
        guard let own = originPinLastMessage, lastError == own else { return nil }
        clearPinMessage()
        return own
    }

    /// F12: clears `lastError` only when it still holds this feature's own message.
    func clearPinMessage() {
        if let own = originPinLastMessage, lastError == own {
            lastError = nil
            lastErrorIsBenign = false
        }
        originPinLastMessage = nil
    }

    // MARK: - Recording

    /// Saves `address` as `projectID`'s pin (a clone, publish, convert or peer path, or the sheet's confirmation) and
    /// refreshes the registry, the GitHub state and the project's activity. The scheme is lower-cased first. An address that
    /// carries a password (or a token-shaped user name) is stored without it and the note M105 is posted; one that cannot be
    /// pinned at all stores nothing and says why in `lastError`. The pin keeps the name of the one it replaces (`origin`
    /// for a first one). Returns the stored pin.
    @discardableResult
    func recordOriginPin(
        projectID: ProjectID, address: String, source: HostGitOriginPin.Source, sourceDeviceID: String?,
        lfsURL: String? = nil, lfsPushURL: String? = nil
    ) async -> HostGitOriginPin? {
        var usable = HostGitOriginPinRules.normalized(address.trimmingCharacters(in: .whitespacesAndNewlines))
        if let problem = HostGitOriginPinRules.problem(with: usable) {
            guard problem == .carriesPassword, let stripped = HostGitOriginPinRules.withoutPassword(usable) else {
                setPinMessage(HostGitNoticeTexts.pinProblem(problem))
                HostGitNotices.log(
                    "hostgit.pin.refused project=\(Self.pinLogID(projectID)) problem=\(problem.rawValue)", dedupeKey: nil)
                return nil
            }
            usable = stripped
            setPinMessage(HostGitNoticeTexts.pinProblem(.carriesPassword, withoutPassword: stripped))
            lastErrorIsBenign = true
        }
        let existing = (try? await database.remotePins(projectID: projectID))?.first { $0.role == .pushAndFetch }
        let pin = HostGitOriginPin(
            projectID: projectID, name: existing?.name ?? "origin", fetchURL: usable, pushURL: nil, lfsURL: lfsURL,
            lfsPushURL: lfsPushURL, source: source, sourceDeviceID: sourceDeviceID, confirmedAt: now(),
            confirmedOnDeviceID: hydrangeaOwnerDeviceIDProvider.value() ?? "local")
        do {
            try await database.saveRemotePin(pin)
        } catch {
            setPinMessage("Couldn’t save this project's address: \(error)")
            HostGitNotices.log("hostgit.pin.save-failed project=\(Self.pinLogID(projectID))", dedupeKey: nil)
            return nil
        }
        await registerInRegistry(pin)
        HostGitNotices.log(
            "hostgit.pin.saved project=\(Self.pinLogID(projectID)) source=\(source.rawValue)", dedupeKey: nil)
        await afterPinSaved(projectID)
        return pin
    }

    /// F3: after any pin is saved or changed, exactly what a git-remote mutation does: the GitHub identity (a cached "not
    /// GitHub" answer included) is forgotten, the snapshot dropped, the panel refreshed and the project's activity noted.
    private func afterPinSaved(_ projectID: ProjectID) async {
        guard let project = originPinKnownProject(projectID) else { return }
        await refreshAfterRemoteChange(root: project.rootPath)
    }

    /// A clone's pin: the address the user typed (or a paired device sent), for a project that is not exempt. An address
    /// that cannot be pinned leaves the project without one (the first push asks, and the sheet says why).
    func recordPinOfClonedProject(
        _ project: Project, address: String, source: HostGitOriginPin.Source, sourceDeviceID: String?
    ) async {
        guard originPinApplies(to: project) else { return }
        // A clone from a local folder, a `file://` or another address that cannot be pinned (and has no password to drop)
        // is a clone like any other: no pin and no message here; the first push asks, and the sheet says why (M104).
        let trimmed = HostGitOriginPinRules.normalized(address.trimmingCharacters(in: .whitespacesAndNewlines))
        if let problem = HostGitOriginPinRules.problem(with: trimmed) {
            guard problem == .carriesPassword, HostGitOriginPinRules.withoutPassword(trimmed) != nil else {
                HostGitNotices.log(
                    "hostgit.pin.skipped project=\(Self.pinLogID(project.id)) problem=\(problem.rawValue)", dedupeKey: nil)
                return
            }
        }
        await recordOriginPin(projectID: project.id, address: trimmed, source: source, sourceDeviceID: sourceDeviceID)
    }

    /// F2, A2: a seed or a paired device SENT `address`, and it matched `project` (read through the project's own
    /// agent-writable `origin`), a project the pin governs that has no pin. The address that was sent (never the
    /// repository's own) becomes its pin only when ALL of these hold:
    ///  1. this process is a headless runner (`meshSelfKind == .cloud`, which only `nucleicd` sets before it starts): it has no
    ///     sheet to ask with. Any process that can show the sheet (`.mac`, and every other kind) never adopts: the project is
    ///     matched, stays without a pin, and the sheet asks at its first network action;
    ///  2. exactly ONE project matches the sent address (`uniqueMatch`);
    ///  3. the project's folder name is a name `addClonedProject` gives a clone of that address (`ProjectCloner.repoFolderName`,
    ///     or that name with the numeric suffix `uniqueDestination` adds): an agent cannot rename the folder it lives in, and it
    ///     can write an `origin`;
    ///  4. no other seed of the same list (`otherSeedFolders`: the folder names of the seeds with another address) and no other
    ///     active project of this runner (pinned or not) has a folder name in the SAME FAMILY as the address's folder name
    ///     (`folderNameInFamily`): two repositories with one last path component (`me/widgets`, `upstream/widgets`) cannot be told
    ///     apart by the folder, so a project whose agent pointed `origin` at the other one is never given the sent address.
    /// Otherwise one log line says it was skipped and why (a project hash and a reason code: no address) and the project stays
    /// without a pin. A project that already has a pin keeps it (it was matched by that pin).
    func adoptSentAddressAsPin(
        _ project: Project, address: String, source: HostGitOriginPin.Source, sourceDeviceID: String?,
        uniqueMatch: Bool, otherSeedFolders: [String] = []
    ) async {
        guard originPinApplies(to: project), originPin(for: project) == nil else { return }
        let refusal: String?
        if meshSelfKind != .cloud {
            refusal = "window"
        } else if !uniqueMatch {
            refusal = "several-matches"
        } else if !Self.folderNameFits(rootPath: project.rootPath, address: address) {
            refusal = "folder-name"
        } else if sameNameFamilyIsShared(with: project, address: address, otherSeedFolders: otherSeedFolders) {
            refusal = "same-name-family"
        } else {
            refusal = nil
        }
        if let refusal {
            HostGitNotices.log(
                "hostgit.pin.adopt-skipped project=\(Self.pinLogID(project.id)) why=\(refusal)", dedupeKey: nil)
            return
        }
        await recordPinOfClonedProject(project, address: address, source: source, sourceDeviceID: sourceDeviceID)
        if originPin(for: project) != nil {
            HostGitNotices.log(
                "hostgit.pin.adopted-sent project=\(Self.pinLogID(project.id)) source=\(source.rawValue)", dedupeKey: nil)
        }
    }

    /// Whether the last component of `rootPath` is the folder `addClonedProject` gives a clone of `address`: the name
    /// `ProjectCloner.repoFolderName` makes from it, or that name followed by `-<n>` (`n` 2 or more, digits only: what
    /// `ProjectCloner.uniqueDestination` adds when the name is taken).
    nonisolated static func folderNameFits(rootPath: String, address: String) -> Bool {
        folderNameInFamily((rootPath as NSString).lastPathComponent, of: ProjectCloner.repoFolderName(fromGitURL: address))
    }

    /// Whether `name` is in the name family of `folder`: `folder` itself, or `folder` followed by `-<n>` (`n` 2 or more, digits
    /// only).
    nonisolated static func folderNameInFamily(_ name: String, of folder: String) -> Bool {
        if name == folder { return true }
        guard name.hasPrefix(folder + "-") else { return false }
        let suffix = name.dropFirst(folder.count + 1)
        return !suffix.isEmpty && suffix.allSatisfy { $0.isASCII && $0.isNumber } && (Int(suffix) ?? 0) >= 2
    }

    /// Whether another seed of the same list, or another active project of this runner (pinned or not), has a folder name in
    /// the name family of `address`'s folder name: the one fact that the folder cannot tell apart two repositories with the
    /// same last path component.
    private func sameNameFamilyIsShared(with project: Project, address: String, otherSeedFolders: [String]) -> Bool {
        let folder = ProjectCloner.repoFolderName(fromGitURL: address)
        if otherSeedFolders.contains(where: { Self.folderNameInFamily($0, of: folder) }) { return true }
        return projects.contains {
            $0.id != project.id && Self.folderNameInFamily(($0.rootPath as NSString).lastPathComponent, of: folder)
        }
    }

    /// Convert to Nucleic Control (S6): the new project gets a pin ONLY when the source project has one (copied, source
    /// `converted`): the user confirmed it there. A source without a pin, exempt or not, gives none: the sheet asks at the
    /// first network action, with the new clone's own `origin` (written by `ProjectCloner.adoptUpstreamRemote` as repository
    /// data) as the suggestion.
    func copyOriginPin(from sourceID: ProjectID, to project: Project) async {
        guard originPinApplies(to: project) else { return }
        guard let source = (try? await database.remotePins(projectID: sourceID))?.first(where: { $0.role == .pushAndFetch }),
              let valid = HostGitOriginPinRules.validated(source)
        else { return }
        let pin = HostGitOriginPin(
            projectID: project.id, name: valid.name, fetchURL: valid.fetchURL, pushURL: valid.pushURL,
            lfsURL: valid.lfsURL, lfsPushURL: valid.lfsPushURL, source: .converted, sourceDeviceID: nil,
            confirmedAt: now(), confirmedOnDeviceID: hydrangeaOwnerDeviceIDProvider.value() ?? "local")
        guard (try? await database.saveRemotePin(pin)) != nil else { return }
        await registerInRegistry(pin)
        HostGitNotices.log("hostgit.pin.saved project=\(Self.pinLogID(project.id)) source=converted", dedupeKey: nil)
        await afterPinSaved(project.id)
    }

    /// The registry (what the runner and the nonisolated call sites read) from the store: every pin of a project this
    /// run knows and whose repository is not exempt, each with its canonical root and the common git directory as the
    /// resolver spells it. A pin the store holds that fails the rules again (an address that cannot be pinned, an
    /// unknown value) counts as no pin (fail closed; one log line, no address). The resolving reads files, so it runs off
    /// the main actor; a failed read of the store leaves the registry as it was. Banner rows of a project that is no longer
    /// known or no longer governed are cleared.
    func reloadOriginPins() async {
        installPinRequiredHandler()
        guard let stored = try? await database.allRemotePins() else { return }
        var pins: [HostGitOriginPin] = []
        for pin in stored {
            if let valid = HostGitOriginPinRules.validated(pin) {
                pins.append(valid)
            } else {
                HostGitNotices.log("hostgit.pin.invalid-stored project=\(Self.pinLogID(pin.projectID))", dedupeKey: nil)
            }
        }
        let trust = HostGitTrust.current
        let items: [(pin: HostGitOriginPin, root: String)] = pins.compactMap { pin in
            originPinKnownProject(pin.projectID).map { (pin: pin, root: $0.rootPath) }
        }
        let noticed: [(id: ProjectID, root: String?)] = originPinNotices.keys.map { id in
            (id: id, root: originPinKnownProject(id)?.rootPath)
        }
        let seams = HostGitOriginPinTestSeams.current
        let (entries, stale) = await Task.detached(priority: .utility) {
            seams.run {
                let entries = items.compactMap { item in Self.registryEntry(pin: item.pin, root: item.root, trust: trust) }
                let stale = noticed.filter { notice in
                    guard let root = notice.root else { return true }
                    return !HostGitOriginPinRules.governs(root: root, trust: trust)
                }.map(\.id)
                return (entries, stale)
            }
        }.value
        HostGitOriginPinRegistry.shared.replaceAll(entries)
        for id in stale {
            originPinNotices[id] = nil
            originPinHeldBack[id] = nil
        }
        originPinRevision += 1
        // B2: a project that has a pin by now (the registry was empty when a turn ended before this reload, or the store
        // changed) shows no banner row, and its held-back ships run again.
        for entry in entries where originPinNotices[entry.pin.projectID] != nil || originPinHeldBack[entry.pin.projectID] != nil {
            originPinNotices[entry.pin.projectID] = nil
            await rerunHeldBackShips(for: entry.pin.projectID)
        }
    }

    /// The posts of code that has no `AppStore` (a session's tunnel host) reach the banner through this one handler.
    private func installPinRequiredHandler() {
        HostGitOriginPinRegistry.shared.setRequiredHandler { [weak self] required in
            Task { @MainActor in await self?.noteOriginPinRequired(required, manual: false) }
        }
    }

    /// Puts one pin into the registry (after a save), resolving its project's root off the main actor. B2: this is the one
    /// place every path that gives a project a pin or changes it passes (the sheet, Publish to GitHub, Convert's copy, the
    /// runner's adoption, a clone), so it is also where the project's banner row is cleared (it would now be false) and the
    /// ships that were held back for want of a pin run again.
    private func registerInRegistry(_ pin: HostGitOriginPin) async {
        guard let project = originPinKnownProject(pin.projectID) else { return }
        let trust = HostGitTrust.current
        let root = project.rootPath
        let seams = HostGitOriginPinTestSeams.current
        let entry = await Task.detached(priority: .utility) {
            seams.run { Self.registryEntry(pin: pin, root: root, trust: trust) }
        }.value
        if let entry {
            HostGitOriginPinRegistry.shared.set(
                entry.pin, canonicalRoot: entry.canonicalRoot, commonDirectory: entry.commonDirectory)
        } else {
            HostGitOriginPinRegistry.shared.remove(projectID: pin.projectID)
        }
        HostGitOriginPinRegistry.shared.forgetNotified(projectID: pin.projectID)
        originPinRevision += 1
        originPinNotices[pin.projectID] = nil
        if entry != nil { await rerunHeldBackShips(for: pin.projectID) }
    }

    /// nil for a project that is exempt (the registry serves only the projects the pin governs).
    nonisolated private static func registryEntry(
        pin: HostGitOriginPin, root: String, trust: HostGitTrustSnapshot
    ) -> (pin: HostGitOriginPin, canonicalRoot: String, commonDirectory: String?)? {
        guard HostGitOriginPinRules.governs(root: root, trust: trust) else { return nil }
        var common: String?
        if case .success(let location) = HostGitLocationResolver.checkWorkTree(root, trust: trust) {
            common = location.commonDirectory
        }
        return (pin: pin, canonicalRoot: GitWorktreeManager.canonical(root), commonDirectory: common)
    }

    // MARK: - Publish to GitHub (F3)

    /// Why Publish to GitHub must not run (and is not offered) for the project at `root`; nil when it may. A project the
    /// pin governs may be published only when it has no pin AND its repository's own data shows no GitHub remote: with a
    /// pin the refusal is M113 (it points to Change… on the Remotes card); without one, a GitHub remote in the repository
    /// data says the project already has a GitHub origin.
    func publishRefusalUnderPin(root: String) async -> String? {
        guard originPinApplies(toRoot: root) else { return nil }
        if let id = originPinProjectID(forRoot: root), HostGitOriginPinRegistry.shared.pushPin(forProject: id) != nil {
            return HostGitNoticeTexts.pinPublishRefused
        }
        let remotes = await repositoryRemotes(root: root)
        if remotes.contains(where: { remote in remote.dataAddress.flatMap { GitHubRepoID.from(remoteURL: $0) } != nil }) {
            return "This project already has a GitHub origin."
        }
        return nil
    }

    // MARK: - Small helpers

    /// `refs/nucleic/pin-pushed/<branch>` set to `source` (a commit or `HEAD`) after a push the app made; best-effort. The
    /// app's own record of "pushed at the pin" (F8): the repository's own remotes never write it.
    func recordPushedRef(branch: String, root: String, source: String) async {
        _ = try? await GitRunner().run(HostGitOriginPinArguments.updatePushedRef(branch: branch, commit: source), in: root)
    }

    /// The Remotes card's edit controls in a project that has a pin (Q3 a).
    func refuseRemoteEditUnderPin() -> Bool {
        setPinMessage(HostGitNoticeTexts.pinRemotesReadOnly)
        return false
    }

    /// The host the user's OWN rewrite rules (system and global files) send `address` to, when it differs from the
    /// address's own host (D-4); nil when none applies or the rules cannot be read. As git applies them: the longest
    /// matching prefix, `pushInsteadOf` rules first (a push uses them when any matches) and `insteadOf` otherwise; and a
    /// `[remote "<address>"]` section of the user's files with a `pushurl` or `url` (the address is then its name).
    private func usersOwnRewriteHost(for address: String?) async -> String? {
        guard let address, HostGitOriginPinRules.problem(with: address) == nil else { return nil }
        let probe = await GitRunner().inertProbe(trust: HostGitTrust.current)
        func listing(_ pattern: String) async -> [(key: String, value: String)] {
            guard let text = try? await probe(["config", "--get-regexp", pattern], NSTemporaryDirectory()) else { return [] }
            return text.split(separator: "\n").compactMap { line in
                line.firstIndex(of: " ").map { (String(line[line.startIndex..<$0]), String(line[line.index(after: $0)...])) }
            }
        }
        func rewritten(_ rules: [(key: String, value: String)], suffix: String) -> String? {
            var best: (prefix: String, base: String)?
            for rule in rules {
                guard rule.key.hasPrefix("url."), rule.key.hasSuffix(suffix), !rule.value.isEmpty,
                      address.utf8.starts(with: rule.value.utf8)
                else { continue }
                let base = String(rule.key.dropFirst("url.".count).dropLast(suffix.count))
                if best == nil || rule.value.utf8.count > best!.prefix.utf8.count { best = (rule.value, base) }
            }
            return best.map { $0.base + String(decoding: Array(address.utf8.dropFirst($0.prefix.utf8.count)), as: UTF8.self) }
        }
        let pushRules = await listing("^url\\..*\\.pushinsteadof$")
        let fetchRules = await listing("^url\\..*\\.insteadof$")
        var target = rewritten(pushRules, suffix: ".pushinsteadof") ?? rewritten(fetchRules, suffix: ".insteadof")
        let section = await listing("^remote\\..*\\.(push)?url$").filter { $0.key.hasPrefix("remote.\(address).") }
        if let override = section.last(where: { $0.key.hasSuffix(".pushurl") }) ?? section.last { target = override.value }
        guard let target, let host = HostGitOriginPinRules.shownHost(target), host != HostGitOriginPinRules.shownHost(address)
        else { return nil }
        return host
    }

    nonisolated static func pinLogID(_ id: ProjectID) -> String {
        HostGitNotices.repositoryHash(commonDirectory: id.rawValue)
    }

    private func logPinRequired(_ required: HostGitOriginPinRequired) {
        HostGitNotices.log(
            "hostgit.pin.required project=\(Self.pinLogID(required.projectID)) action=\(required.action.rawValue)",
            dedupeKey: "pin.required.\(required.projectID.rawValue).\(required.action.rawValue)")
    }
}

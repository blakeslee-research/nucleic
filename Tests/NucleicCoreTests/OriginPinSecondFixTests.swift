import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

// H3 landing 1b, the second fix round of the origin pin (rulings A2 to A5, B1 to B5): the tests that fit no earlier OriginPin
// file. A1 (the repository's `extensions.partialclone` value) is tested with the real git in `OriginPinFixStoreTests` and
// `OriginPinProfileTests`. Real git in throwaway repositories under the redirected control base (`PinFixture`), no network,
// no real home. Each test names, in its comment, the one edit that makes it fail (the proof rows of
// `h3-pin-proof-rows-fix2.tsv`). A password or token in a fixture is the marker below; leaks are tested with a precomputed
// Boolean, so a failure prints a Boolean and never a value.

#if DEBUG && !os(Windows)

private let secondMarker = "PIN-FIXTURE-NOT-A-SECRET"
private let secondNow = Date(timeIntervalSince1970: 1_700_000_000)

// MARK: - The pure rules

@Suite("Origin pin (second fix round): the rules and the texts", .serialized)
struct OriginPinSecondFixRulesTests {
    /// A4. A `%` in the HOST of an address is refused in every form (a client decodes it, so the host as drawn is not the host
    /// that is contacted); a `%` in the path stays; a percent-encoded user name stays but its DECODED form is judged by the
    /// token-shape rule, so `%67hp_…` is caught. Fails with the host rule removed from `problem(with:)`, or with
    /// `isSecretShapedUser` judging the user as written (proof row A4).
    @Test(.timeLimit(.minutes(2))) func theHostOfAnAddressIsWrittenPlainly() {
        for address in [
            "https://github.com%2eevil.invalid/o/r.git", "http://github%2ecom/o/r.git", "ssh://git@github.com%2eevil.invalid/o/r.git",
            "git@github.com%2eevil.invalid:o/r.git", "https://user@github.com%2eevil.invalid:443/o/r.git",
        ] {
            #expect(HostGitOriginPinRules.problem(with: address) == .hostNotPlain, "a host with a % was accepted")
            #expect(HostGitOriginPinRules.withoutPassword(address) == nil)
        }
        #expect(HostGitSettingsCaption.originPinProblem(.hostNotPlain).contains("host plainly"))
        // The path and a plain percent-encoded user name are untouched.
        #expect(HostGitOriginPinRules.problem(with: "https://github.com/o/r%20x.git") == nil)
        #expect(HostGitOriginPinRules.problem(with: "https://al%69ce@github.com/o/r.git") == nil)
        // The decoded user name is what the token rule judges.
        for user in ["%67hp_x", "%47HP_x", "%67lpat-x", "github%5fpat_x", "x%2daccess-token", String(repeating: "%61", count: 40)] {
            let address = "https://\(user)@github.com/o/r.git"
            #expect(HostGitOriginPinRules.isSecretShapedUser(user), "a percent-encoded token-shaped user was not judged decoded")
            #expect(HostGitOriginPinRules.problem(with: address) == .carriesPassword)
            #expect(HostGitOriginPinRules.withoutPassword(address) == "https://github.com/o/r.git")
        }
        #expect(!HostGitOriginPinRules.isSecretShapedUser(String(repeating: "%61", count: 39)))
        // ssh user names stay, as ever.
        #expect(HostGitOriginPinRules.problem(with: "ssh://%67hp_x@example.invalid/o/r.git") == nil)
    }

    /// A3. What a repository's own configuration may be given: the address WITHOUT any secret (an scp-like address included,
    /// whatever else is wrong with it), and only when it then has no problem at all. An scp-like address with a password-like
    /// userinfo and a non-ASCII byte is written nowhere, and its secret is gone from `withoutSecrets` all the same. Fails with
    /// `withoutSecrets` going through `withoutPassword`'s validity check again, or `writableAddress` not asking for no problem
    /// (proof row A3).
    @Test(.timeLimit(.minutes(2))) func anAddressWithAnyOtherProblemIsNotWritable() {
        let table: [(String, String?)] = [
            ("https://u:\(secondMarker)@example.invalid/o/r.git", "https://u@example.invalid/o/r.git"),
            ("HTTPS://ghp_x@example.invalid/o/r.git", "https://example.invalid/o/r.git"),
            ("u:\(secondMarker)@example.invalid:o/r.git", "u@example.invalid:o/r.git"),
            ("ssh://git@example.invalid/o/r.git", "ssh://git@example.invalid/o/r.git"),
            ("u:\(secondMarker)@example.invalid:p\u{00E4}th/r.git", nil),
            ("git://u:\(secondMarker)@example.invalid/o/r.git", nil),
            ("ext::https://u:\(secondMarker)@example.invalid/o/r", nil),
            ("/a/folder", nil), ("file:///a/folder", nil),
            ("https://example.invalid/o/r.git?x=1", nil),
            ("https://github.com%2eevil.invalid/o/r.git", nil),
        ]
        for (input, expected) in table {
            let actual = HostGitOriginPinRules.writableAddress(input)
            #expect(actual == expected, "wrong result for an address expected \(expected ?? "not writable")")
            let leaked = (actual ?? "").contains(secondMarker)
            #expect(!leaked)
        }
        let scp = HostGitOriginPinRules.withoutSecrets("u:\(secondMarker)@example.invalid:p\u{00E4}th/r.git")
        let kept = scp.contains(secondMarker)
        #expect(!kept, "the scp-like address kept its password because it had a second problem")
        #expect(scp == "u@example.invalid:p\u{00E4}th/r.git")
    }

    /// A5. The limit of a shown address is stated once (`shownFormLimit`): an address whose shown form is cut at it does not
    /// "fit". Fails with `shownFormFits` answering true for a cut form.
    @Test(.timeLimit(.minutes(2))) func theShownFormLimitIsOneNumber() {
        #expect(HostGitOriginPinRules.shownFormLimit == 200)
        var firstCut: Int?
        for length in 150...260 {
            let address = "https://lfs.example.invalid/" + String(repeating: "a", count: length)
            let shown = HostGitOriginPinRules.shownForm(address)
            let fits = HostGitOriginPinRules.shownFormFits(address)
            #expect(fits == !shown.hasSuffix("…") && shown.count <= HostGitOriginPinRules.shownFormLimit)
            if !fits, firstCut == nil { firstCut = length }
        }
        #expect(firstCut != nil && firstCut! > 150 && firstCut! < 200, "no address of 150 to 260 characters was cut")
        #expect(!HostGitOriginPinRules.shownFormFits("/a/folder"), "an address shown as 'this address' fits")
    }

    /// B4. `&` is escaped by `pinMarkdownEscaped` as the other characters are: an entity reference in an address is shown as
    /// written by every caption that takes one, parsed as the sheet parses it. Fails with `&` taken out of the escaped set.
    @Test(.timeLimit(.minutes(2))) func anAmpersandIsEscapedLikeTheOtherCharacters() throws {
        #expect(HostGitNoticeTexts.pinMarkdownEscaped("a&sol;b&commat;c") == "a\\&sol;b\\&commat;c")
        let address = "https://host.example.invalid/o/a&sol;b&commat;c.git"
        for caption in [
            HostGitSettingsCaption.originPinRepositoryNames(address: address, remoteName: "\u{201C}o&amp;rigin\u{201D}"),
            HostGitSettingsCaption.originPinLFSCheckbox(address: address),
            HostGitSettingsCaption.originPinLFSKeepStored(address: address),
        ] {
            let parsed = try AttributedString(
                markdown: caption, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
            let shown = String(parsed.characters)
            #expect(shown.contains("&sol;b&commat;c"), "an entity reference in an address was decoded")
        }
    }

    /// A2's name gate. The folder `addClonedProject` gives a clone of an address: the name `repoFolderName` makes, or that name
    /// with the suffix `uniqueDestination` adds (`-2` and up). Fails with the gate accepting any prefix (proof row A2c).
    @Test(.timeLimit(.minutes(2))) func theFolderNameGateIsExact() {
        let address = "https://github.com/acme/widgets.git"
        for fits in ["/base/widgets", "/base/widgets-2", "/base/widgets-17"] {
            #expect(AppStore.folderNameFits(rootPath: fits, address: address), "\(fits) should fit")
        }
        for refused in ["/base/repo", "/base/widgets-1", "/base/widgets-0", "/base/widgets-", "/base/widgets-two", "/base/widgets2",
                        "/base/widgets-2x", "/base/other-widgets", "/base/widgets/sub"] {
            #expect(!AppStore.folderNameFits(rootPath: refused, address: address), "\(refused) should not fit")
        }
    }
}

// MARK: - The store and the call sites

@MainActor
@Suite("Origin pin (second fix round): the store and the call sites", .serialized, .hostGitTestTrust, .localGitTransport, .isolatedContainerSettings)
struct OriginPinSecondFixStoreTests {
    init() {
        TestProcessGuards.install()
    }

    private func makeStore(worktrees: any WorktreeManaging = GitWorktreeManager(now: { secondNow })) throws
        -> (store: AppStore, database: GRDBMetadataStore)
    {
        let database = try GRDBMetadataStore(path: nil)
        let store = AppStore(
            database: database, worktrees: worktrees,
            transcriptsDir: URL(fileURLWithPath: NSTemporaryDirectory() + "/nucleic-tests-pin-second-sessions", isDirectory: true),
            githubService: nil, now: { secondNow }
        ) { _ in ScriptedBackend { _, _ in } }
        return (store, database)
    }

    private func lfsConfig(_ f: PinFixture, _ text: String?) throws {
        let path = f.repo.root + "/.lfsconfig"
        if let text { try f.repo.write(".lfsconfig", text) } else { try? FileManager.default.removeItem(atPath: path) }
    }

    // MARK: A2

    /// A2, the reviewer's scenario. An agent in project A writes B's address as its `origin`; a seed (a runner) or a paired
    /// device asks for B. A is MATCHED (a retry never clones a second copy) but is not given B's address as its pin: its folder
    /// name does not fit the address that was sent, and an agent cannot rename the folder it lives in. Fails with the folder
    /// gate removed from `adoptSentAddressAsPin` (proof row A2c).
    @Test(.timeLimit(.minutes(2))) func anAgentWrittenOriginIsNotAdoptedWhenTheFolderNameDoesNotFit() async throws {
        let a = try await PinFixture.make()
        try a.agentSets("remote.origin.url", "https://github.com/acme/widgets.git")
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let project = try #require(await store.addProject(name: "A", rootPath: a.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let capture = HostGitLogCapture()
        let first = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: "https://github.com/acme/widgets.git")
        }
        #expect(first?.id == project.id, "the request did not find the project that already points at the address")
        #expect(try await database.remotePins(projectID: project.id).isEmpty, "an agent-written origin became a pin")
        #expect(store.originPin(for: project) == nil)
        let skipLine = capture.lines.map(\.line).first { $0.hasPrefix("hostgit.pin.adopt-skipped") }
        #expect(skipLine?.contains("why=folder-name") == true, "no line says the adoption was skipped and why")
        let leaked = capture.lines.contains { $0.line.contains("github.com") || $0.line.contains("acme") }
        #expect(!leaked, "a log line names the address")
        #expect(store.projects.count == 1, "a second project was cloned")
        // A paired device's request: the same.
        let created = try await store.createProject(
            WireCreateProjectRequest(gitURL: "https://github.com/acme/widgets.git", requestID: "r1"), senderDeviceID: "device-b")
        #expect(created.projectID == project.id)
        #expect(try await database.remotePins(projectID: project.id).isEmpty)
    }

    /// A2. With more than one project that matches the sent address NOTHING is adopted (the first by name is never picked), even
    /// where each folder name fits. Fails with `uniqueMatch` ignored (proof row A2b).
    @Test(.timeLimit(.minutes(2))) func severalProjectsThatMatchAdoptNothing() async throws {
        let a = try await PinFixture.make()
        let b = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let address = "https://github.com/acme/repo.git"
        try a.agentSets("remote.origin.url", address)
        try b.agentSets("remote.origin.url", address)
        let first = try #require(await store.addProject(name: "A", rootPath: a.repo.root, defaultBranch: "main"))
        let second = try #require(await store.addProject(name: "B", rootPath: b.repo.root, defaultBranch: "main"))
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: first.id)
            HostGitOriginPinRegistry.shared.remove(projectID: second.id)
        }
        let capture = HostGitLogCapture()
        let matched = await HostGitNotices.$testCapture.withValue(capture) { await store.projectMatching(remote: address) }
        #expect(matched != nil, "no project was matched")
        let firstPins = try await database.remotePins(projectID: first.id)
        let secondPins = try await database.remotePins(projectID: second.id)
        #expect(firstPins.isEmpty && secondPins.isEmpty, "a pin was adopted among several matches")
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.pin.adopt-skipped") && $0.line.contains("why=several-matches") })
        #expect(store.projects.count == 2)
    }

    /// A2. On a Mac (any process that can show the sheet) a sent address is NEVER adopted: the project is matched, stays
    /// without a pin, nothing is cloned, and the sheet asks at the first network action. The same project and address are
    /// adopted on a runner (`aRunnerRebootDoesNotCloneASecondProject`). Fails with the `meshSelfKind` gate removed (proof row A2a).
    @Test(.timeLimit(.minutes(2))) func aMacNeverAdoptsASentAddress() async throws {
        let f = try await PinFixture.make()
        let address = "https://github.com/acme/repo.git"
        try f.agentSets("remote.origin.url", address)
        let (store, database) = try makeStore()
        #expect(store.meshSelfKind == .mac)
        let project = try #require(await store.addProject(name: "Mac", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let capture = HostGitLogCapture()
        let matched = await HostGitNotices.$testCapture.withValue(capture) { await store.projectMatching(remote: address) }
        #expect(matched?.id == project.id)
        let created = try await HostGitNotices.$testCapture.withValue(capture) {
            try await store.createProject(WireCreateProjectRequest(gitURL: address, requestID: "r2"), senderDeviceID: "device-b")
        }
        #expect(created.projectID == project.id, "the request did not get the project that matches")
        #expect(try await database.remotePins(projectID: project.id).isEmpty, "a Mac adopted a sent address")
        #expect(store.projects.count == 1, "a second project was cloned")
        #expect(capture.lines.contains { $0.line.hasPrefix("hostgit.pin.adopt-skipped") && $0.line.contains("why=window") })
        // The first network action asks.
        store.projectSettingsSheetAppeared(project.id)
        await store.noteOriginPinRequired(HostGitOriginPinRequired(projectID: project.id, action: .fetch), manual: true,
                                          presenter: .projectSettings)
        #expect(store.originPinRequest?.projectID == project.id)
    }

    // MARK: A5

    /// A5. A Git LFS address that the sheet cannot draw in full is not offered: no checkbox, and the reason says why; one that
    /// fits is offered whole. Fails with `shownFormFits` not asked in `lfsConfig(for:)` (proof row A5).
    @Test(.timeLimit(.minutes(2))) func anLFSAddressTooLongToBeDrawnIsNotOffered() async throws {
        let f = try await PinFixture.make()
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Long", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let fitting = "https://lfs.example.invalid/" + String(repeating: "a", count: 120) + "/info/lfs"
        try lfsConfig(f, "[lfs]\n\turl = \(fitting)\n")
        let offer: OriginPinLFSOffer
        switch store.lfsConfig(for: project) {
        case .offer(let value): offer = value
        default: throw PinPlainError(description: "a fitting address was not offered")
        }
        #expect(offer.shown == fitting, "the offer is not drawn whole")

        let tooLong = "https://lfs.example.invalid/" + String(repeating: "b", count: 260) + "/info/lfs"
        try lfsConfig(f, "[lfs]\n\turl = \(tooLong)\n")
        let proposal = await store.originPinProposal(for: project)
        #expect(proposal.lfsOffer == nil, "an address that cannot be drawn whole was offered")
        #expect(proposal.lfsUnusableReason == HostGitNoticeTexts.pinLFSTooLong)
        #expect(OriginPinLFSControls(proposal: proposal).offer == nil)
        // A folder: the usual reason text.
        try lfsConfig(f, "[lfs]\n\turl = /a/folder/lfs\n")
        let folder = await store.originPinProposal(for: project)
        #expect(folder.lfsOffer == nil && folder.lfsUnusableReason == HostGitNoticeTexts.pinProblem(.localPath))
        // No file: nothing to say.
        try lfsConfig(f, nil)
        let none = await store.originPinProposal(for: project)
        #expect(none.lfsOffer == nil && none.lfsUnusableReason == nil)
    }

    // MARK: B1

    /// B1. "Change…" never drops or alters a stored Git LFS address without an act of the user. The five rows of the table
    /// (stored / offer / what the sheet shows / what Return saves), each through the controls the sheet is built from and the
    /// confirmation it calls. Fails with `OriginPinLFSControls` starting every control unticked (proof row B1).
    @Test(.timeLimit(.minutes(3))) func theLFSControlsStartFromTheCurrentPin() async throws {
        let f = try await PinFixture.make()
        let (store, database) = try makeStore()
        let project = try #require(await store.addProject(name: "Lfs", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let address = "https://github.com/o/r.git"
        let first = "https://lfs.example.invalid/team/r.git/info/lfs"
        let second = "https://lfs2.example.invalid/team/r.git/info/lfs"
        func stored() async throws -> (String?, String?) {
            let pin = try #require(try await database.remotePins(projectID: project.id).first)
            return (pin.lfsURL, pin.lfsPushURL)
        }
        /// What the sheet shows, and Return pressed with the controls as they start.
        func sheet(_ proposal: OriginPinProposal) -> (OriginPinLFSControls, OriginPinLFSChoice) {
            let controls = OriginPinLFSControls(proposal: proposal)
            return (controls, controls.choice(offerOn: controls.offerTicked, keepOn: controls.keepTicked))
        }

        // Row 1: stored none, offer none: nothing shown, nothing saved.
        var (controls, choice) = sheet(await store.originPinProposal(for: project))
        #expect(controls.offer == nil && controls.storedShown == nil && !controls.offerTicked && !controls.keepTicked)
        #expect(choice == .none)
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: choice))
        #expect(try await stored() == (nil, nil))

        // Row 2: stored none, offer O: the checkbox, unticked; Return saves none.
        try lfsConfig(f, "[lfs]\n\turl = \(first)\n")
        (controls, choice) = sheet(await store.originPinProposal(for: project))
        let offer = try #require(controls.offer)
        #expect(offer.shown == first && !controls.offerTicked && controls.storedShown == nil && !controls.keepTicked)
        #expect(choice == .none)
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: choice))
        #expect(try await stored() == (nil, nil), "Return saved an LFS address nobody ticked")
        // Ticked by the user: stored as both addresses.
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: controls.choice(offerOn: true, keepOn: false)))
        #expect(try await stored() == (first, first))

        // Row 3: stored O, offer O: the checkbox starts ticked; Return keeps it; "Change…" of the fetch address keeps it.
        (controls, choice) = sheet(await store.originPinProposal(for: project))
        #expect(controls.offerTicked && controls.storedShown == nil && !controls.keepTicked)
        #expect(choice == .offer(offer))
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: choice))
        #expect(try await stored() == (first, first), "Return dropped the stored LFS address")
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://other.example.invalid/o/r.git", lfs: choice))
        #expect(try await stored() == (first, first), "changing only the fetch address dropped it")
        // Unticked by the user: none.
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: controls.choice(offerOn: false, keepOn: false)))
        #expect(try await stored() == (nil, nil))
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: controls.choice(offerOn: true, keepOn: false)))

        // Row 4: stored S, a different offer O2: both controls; "keep S" ticked, the checkbox for O2 unticked; Return keeps S.
        try lfsConfig(f, "[lfs]\n\turl = \(second)\n")
        (controls, choice) = sheet(await store.originPinProposal(for: project))
        let other = try #require(controls.offer)
        #expect(other.shown == second && !controls.offerTicked)
        #expect(controls.storedShown == first && controls.keepTicked)
        #expect(choice == .keepStored)
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: choice))
        #expect(try await stored() == (first, first), "Return replaced the stored LFS address with the file's")
        #expect(await store.confirmOriginPin(projectID: project.id, address: "https://other.example.invalid/o/r.git", lfs: choice))
        #expect(try await stored() == (first, first), "changing only the fetch address altered the stored LFS address")
        // The user takes the file's: stored O2 (both addresses).
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: controls.choice(offerOn: true, keepOn: false)))
        #expect(try await stored() == (second, second))
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: OriginPinLFSControls(proposal: await store.originPinProposal(for: project))
                .choice(offerOn: false, keepOn: false)))
        #expect(try await stored() == (nil, nil), "unticking both did not store none")
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: .offer(offer)))

        // Row 5: stored S, no offer (the file is gone): "keep S", ticked; Return keeps it; unticked: none.
        try lfsConfig(f, nil)
        (controls, choice) = sheet(await store.originPinProposal(for: project))
        #expect(controls.offer == nil && controls.storedShown == first && controls.keepTicked)
        #expect(choice == .keepStored)
        #expect(await store.confirmOriginPin(projectID: project.id, address: address, lfs: choice))
        #expect(try await stored() == (first, first), "Return dropped a stored LFS address the file no longer offers")
        #expect(await store.confirmOriginPin(
            projectID: project.id, address: address, lfs: controls.choice(offerOn: false, keepOn: false)))
        #expect(try await stored() == (nil, nil))
    }

    // MARK: B2

    /// B2. Whenever a project gains or changes a pin by ANY path its banner row is cleared and its held-back ships are re-run,
    /// from the one place every path passes (the registry update): a save by Publish to GitHub or a clone (`recordOriginPin`),
    /// Convert's copy, a runner's adoption, and a reload from the store. Fails with the clearing moved back into
    /// `confirmOriginPin` alone (proof row B2).
    @Test(.timeLimit(.minutes(3))) func everyPathThatGivesAProjectAPinClearsItsBannerAndRerunsTheHeldBackShips() async throws {
        let (store, database) = try makeStore()
        func hold(_ project: Project) {
            store.originPinNotices[project.id] = .push
            store.originPinHeldBack[project.id] = [SessionID(rawValue: "held-\(project.id.rawValue.prefix(6))")]
        }
        func released(_ project: Project) -> Bool {
            store.originPinNotices[project.id] == nil && store.originPinHeldBack[project.id] == nil
        }

        // Publish to GitHub and the clone paths: `recordOriginPin`.
        let a = try await PinFixture.make()
        let projectA = try #require(await store.addProject(name: "A", rootPath: a.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: projectA.id) }
        hold(projectA)
        _ = try #require(await store.recordOriginPin(
            projectID: projectA.id, address: "https://github.com/acme/a.git", source: .published, sourceDeviceID: nil))
        #expect(released(projectA), "a Publish to GitHub left the banner row and the held-back ships")

        // Convert's copy.
        let b = try await PinFixture.make()
        let projectB = try #require(await store.addProject(name: "B", rootPath: b.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: projectB.id) }
        hold(projectB)
        await store.copyOriginPin(from: projectA.id, to: projectB)
        #expect(store.originPin(for: projectB)?.source == .converted)
        #expect(released(projectB), "Convert's copy left the banner row and the held-back ships")

        // A runner's adoption (in a store of its own: another project whose folder is named like the address's would stop it).
        let c = try await PinFixture.make()
        try c.agentSets("remote.origin.url", "https://github.com/acme/repo.git")
        let (runner, _) = try makeStore()
        runner.meshSelfKind = .cloud
        let projectC = try #require(await runner.addProject(name: "C", rootPath: c.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: projectC.id) }
        runner.originPinNotices[projectC.id] = .push
        runner.originPinHeldBack[projectC.id] = [SessionID(rawValue: "held-c")]
        _ = await runner.projectMatching(remote: "https://github.com/acme/repo.git")
        #expect(runner.originPin(for: projectC)?.source == .clone)
        #expect(runner.originPinNotices[projectC.id] == nil && runner.originPinHeldBack[projectC.id] == nil,
                "a runner's adoption left the banner row and the held-back ships")

        // A reload from the store: a pin saved there without the registry (a launch whose first turn ended early).
        let d = try await PinFixture.make()
        let projectD = try #require(await store.addProject(name: "D", rootPath: d.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: projectD.id) }
        try await database.saveRemotePin(HostGitOriginPin(
            projectID: projectD.id, fetchURL: "https://github.com/acme/d.git", source: .confirmed, confirmedOnDeviceID: "d"))
        hold(projectD)
        await store.reloadOriginPins()
        #expect(released(projectD), "a reload left the banner row and the held-back ships of a project that has a pin")
        // A project without a pin keeps its row.
        let e = try await PinFixture.make()
        let projectE = try #require(await store.addProject(name: "E", rootPath: e.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: projectE.id) }
        hold(projectE)
        await store.reloadOriginPins()
        #expect(store.originPinNotices[projectE.id] == .push && store.originPinHeldBack[projectE.id] != nil)
    }

    // MARK: B3

    /// B3. A `.projectSettings` request can only be made while that project's settings sheet is on screen, and is dropped the
    /// moment it goes away, including one made just after it closed: it never pops up by itself the next time Settings opens.
    /// A `.window` request that arrives while a settings sheet covers the window leaves the banner row as the way back. Fails
    /// with the open-sheet check removed from `presentOriginPinSheet` (proof row B3).
    @Test(.timeLimit(.minutes(2))) func aSettingsRequestNeedsItsSettingsSheet() async throws {
        let f = try await PinFixture.make()
        try f.agentSets("remote.origin.url", "https://repo.example.invalid/o/r.git")
        let (store, _) = try makeStore()
        let project = try #require(await store.addProject(name: "Sheet", rootPath: f.repo.root, defaultBranch: "main"))
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }

        // No settings sheet: nothing is requested.
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .repository, presenter: .projectSettings)
        #expect(store.originPinRequest == nil, "a settings request was made with no settings sheet up")
        // The sheet is up: requested; it goes away: dropped.
        store.projectSettingsSheetAppeared(project.id)
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .repository, presenter: .projectSettings)
        #expect(store.originPinRequest?.presenter == .projectSettings)
        store.projectSettingsSheetDisappeared(ProjectID.generate())   // another project's sheet: nothing happens
        #expect(store.originPinRequest != nil)
        store.projectSettingsSheetDisappeared(project.id)
        #expect(store.originPinRequest == nil, "the request outlived its settings sheet")
        // Made just after it closed: dropped at once, and it is not there when Settings opens again.
        await store.presentOriginPinSheet(for: project, action: nil, prefill: .repository, presenter: .projectSettings)
        #expect(store.originPinRequest == nil)
        store.projectSettingsSheetAppeared(project.id)
        #expect(store.originPinRequest == nil, "a request popped up by itself when Settings opened")
        // A window request while the settings sheet is up: the banner row stands as the way back.
        await store.noteOriginPinRequired(HostGitOriginPinRequired(projectID: project.id, action: .pullRequest), manual: true)
        #expect(store.originPinRequest?.presenter == .window)
        #expect(store.originPinNotices[project.id] == .pullRequest, "no way back from a window request that a sheet covers")
        store.projectSettingsSheetDisappeared(project.id)
        #expect(store.originPinRequest?.presenter == .window, "closing Settings dropped a request of the window")
    }

    // MARK: B5

    /// B5. The unpushed-work gate's fallback `ls-remote` (asked when no `refs/nucleic/pin-pushed/<branch>` record exists) is
    /// asked at most once per branch tip: a tip the pin did not have at the first ask is not asked about again (here the pin
    /// gets it by a push the app did not make and the gate still answers "unpushed" without asking), and a new tip is asked
    /// about. Fails with the memory removed from `hasUnpushedWork` (proof row B5).
    @Test(.timeLimit(.minutes(2))) func theGatesPinLsRemoteIsAskedOnceForABranchTip() async throws {
        let f = try await PinFixture.make()
        defer { f.unregister() }
        let pin = f.pin()
        try f.register(pin)
        let manager = GitWorktreeManager(now: { secondNow })
        let wt = try await manager.create(for: SessionID(rawValue: "s5"), in: f.repo.project(), base: "main", slug: "once")
        try f.repo.write("once.txt", "1\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "work"))
        // The first ask: the pin has no such branch.
        #expect(try await manager.hasUnpushedWork(wt, pin: pin))
        // The pin gets the tip by a push the app did not make: a second ask would see it.
        _ = try PinPlain.run(["push", f.goodURL, "HEAD:refs/heads/\(wt.branch)"], in: wt.path)
        #expect(try await manager.hasUnpushedWork(wt, pin: pin), "the pin was asked again about the same tip")
        #expect(try f.resolve("refs/nucleic/pin-pushed/\(wt.branch)", in: f.repo.root) == nil)
        // A new tip is asked about, and answered from the pin.
        try f.repo.write("once2.txt", "2\n", in: wt.path)
        try await manager.finalize(wt, commit: .auto(message: "more"))
        _ = try PinPlain.run(["push", f.goodURL, "HEAD:refs/heads/\(wt.branch)"], in: wt.path)
        #expect(try await manager.hasUnpushedWork(wt, pin: pin) == false, "a new tip was not asked about")
    }

    // MARK: Which project is the one that was asked for, and the name family

    /// A project of the fixture: its `origin` written as an agent would, and its folder renamed to `folder` (the folder a clone
    /// of `acme/<folder>` gets), then registered under `name`.
    private func addProject(
        _ store: AppStore, _ f: PinFixture, name: String, origin: String?, folder: String? = nil
    ) async throws -> Project {
        if let origin { try f.agentSets("remote.origin.url", origin) }
        var root = f.repo.root
        if let folder {
            root = f.repo.container + "/" + folder
            try FileManager.default.moveItem(atPath: f.repo.root, toPath: root)
        }
        return try #require(await store.addProject(name: name, rootPath: root, defaultBranch: "main"))
    }

    private func adoptionLines(_ capture: HostGitLogCapture) -> [String] {
        capture.lines.map(\.line).filter { $0.hasPrefix("hostgit.pin.adopt") }
    }

    /// R3-3. When several projects match a sent address the one IDENTIFIED BY ITS PIN is returned, never the first by name: B is
    /// pinned to its address and "Alpha" (which sorts first) is unpinned with an agent-written `origin` that names B's address.
    /// A request for B's address (a seed, or a paired device's `createProject`) is answered with B, and nothing is adopted for
    /// Alpha, on a runner as well. With a pinned project and several unpinned ones that match, the pinned one still wins. Fails
    /// with the preference for a pinned project removed from `projectMatching` (proof row R3-3).
    @Test(.timeLimit(.minutes(2))) func theProjectIdentifiedByItsPinIsTheOneThatMatches() async throws {
        let address = "https://github.com/acme/repo.git"
        let a = try await PinFixture.make()
        let b = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud   // adoption would be possible here; only the preference stops it
        let alpha = try await addProject(store, a, name: "Alpha", origin: address)
        let bravo = try await addProject(store, b, name: "Bravo", origin: nil)
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: alpha.id)
            HostGitOriginPinRegistry.shared.remove(projectID: bravo.id)
        }
        _ = try #require(await store.recordOriginPin(
            projectID: bravo.id, address: address, source: .confirmed, sourceDeviceID: nil))
        let capture = HostGitLogCapture()
        let matched = await HostGitNotices.$testCapture.withValue(capture) { await store.projectMatching(remote: address) }
        #expect(matched?.id == bravo.id, "the request was answered with the project that only names the address")
        let created = try await HostGitNotices.$testCapture.withValue(capture) {
            try await store.createProject(WireCreateProjectRequest(gitURL: address, requestID: "r3"), senderDeviceID: "device-b")
        }
        #expect(created.projectID == bravo.id, "a device's request was answered with the project that only names the address")
        #expect(try await database.remotePins(projectID: alpha.id).isEmpty, "something was adopted for the unpinned project")
        #expect(store.originPin(for: alpha) == nil)
        #expect(adoptionLines(capture).isEmpty, "an adoption was attempted")
        #expect(store.projects.count == 2, "a project was cloned")

        // Two unpinned projects and a pinned one that sorts last: the pinned one.
        let c = try await PinFixture.make()
        let d = try await PinFixture.make()
        let (second, _) = try makeStore()
        second.meshSelfKind = .cloud
        let first = try await addProject(second, c, name: "A1", origin: address)
        let middle = try await addProject(second, d, name: "A2", origin: address)
        let e = try await PinFixture.make()
        let last = try await addProject(second, e, name: "Zulu", origin: nil)
        defer {
            for project in [first, middle, last] { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        }
        _ = try #require(await second.recordOriginPin(
            projectID: last.id, address: address, source: .confirmed, sourceDeviceID: nil))
        #expect(await second.projectMatching(remote: address)?.id == last.id)
        #expect(second.originPin(for: first) == nil && second.originPin(for: middle) == nil)
        f_keepAlive(a, b, c, d, e)
    }

    /// R3-1, the reviewer's scenario with a second project of the same name family on the runner. A (folder `widgets`) has an
    /// agent-written `origin` that names `acme/widgets`; another project's folder is `widgets-2` (or `widgets`): the folder
    /// cannot tell `acme/widgets` from the repository the other project was cloned from, so A is matched but NOT given the sent
    /// address; the log line says `same-name-family` and names no address. A project whose folder is outside the family does
    /// not stop it. Fails with the family check removed from `adoptSentAddressAsPin` (proof row R3-1a).
    @Test(.timeLimit(.minutes(2))) func aSecondProjectOfTheSameNameFamilyStopsTheAdoption() async throws {
        let address = "https://github.com/acme/widgets.git"
        for neighbour in ["widgets-2", "widgets", "widgets-17"] {
            let a = try await PinFixture.make()
            let b = try await PinFixture.make()
            let (store, database) = try makeStore()
            store.meshSelfKind = .cloud
            let project = try await addProject(store, a, name: "A", origin: address, folder: "widgets")
            let other = try await addProject(
                store, b, name: "B", origin: "https://github.com/upstream/widgets.git", folder: neighbour)
            defer {
                HostGitOriginPinRegistry.shared.remove(projectID: project.id)
                HostGitOriginPinRegistry.shared.remove(projectID: other.id)
            }
            let capture = HostGitLogCapture()
            let matched = await HostGitNotices.$testCapture.withValue(capture) { await store.projectMatching(remote: address) }
            #expect(matched?.id == project.id, "the project that names the address was not matched (\(neighbour))")
            #expect(try await database.remotePins(projectID: project.id).isEmpty, "adopted next to \(neighbour)")
            #expect(adoptionLines(capture).contains { $0.contains("adopt-skipped") && $0.contains("why=same-name-family") },
                    "no line says why (\(neighbour))")
            let leaked = capture.lines.contains {
                $0.line.contains("github.com") || $0.line.contains("acme") || $0.line.contains("upstream")
            }
            #expect(!leaked, "a log line names an address")
            #expect(store.projects.count == 2, "a project was cloned")
            f_keepAlive(a, b)
        }
        // A neighbour outside the family does not stop it.
        let a = try await PinFixture.make()
        let b = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let project = try await addProject(store, a, name: "A", origin: address, folder: "widgets")
        let other = try await addProject(store, b, name: "B", origin: nil, folder: "widgets-x")
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: project.id)
            HostGitOriginPinRegistry.shared.remove(projectID: other.id)
        }
        #expect(await store.projectMatching(remote: address)?.id == project.id)
        #expect(try await database.remotePins(projectID: project.id).first?.source == .clone, "a neighbour outside the family stopped it")
        f_keepAlive(a, b)
    }

    /// R3-1, a second SEED of the same list. The seed loop passes the folder names of the seeds with another address: one in the
    /// family (`widgets`, `widgets-2`) stops the adoption, one outside (`gadgets`, `widgets2`, `widgets-1`) does not. Fails with
    /// `otherSeedFolders` ignored by the gate (proof row R3-1b).
    @Test(.timeLimit(.minutes(2))) func aSecondSeedOfTheSameNameFamilyStopsTheAdoption() async throws {
        let address = "https://github.com/acme/widgets.git"
        let a = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let project = try await addProject(store, a, name: "A", origin: address, folder: "widgets")
        defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
        let capture = HostGitLogCapture()
        for family in [["widgets"], ["gadgets", "widgets-2"]] {
            let matched = await HostGitNotices.$testCapture.withValue(capture) {
                await store.projectMatching(remote: address, otherSeedFolders: family)
            }
            #expect(matched?.id == project.id)
            #expect(try await database.remotePins(projectID: project.id).isEmpty, "adopted next to a seed named \(family)")
        }
        #expect(adoptionLines(capture).filter { $0.contains("why=same-name-family") }.count == 2)
        let outside = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: address, otherSeedFolders: ["gadgets", "widgets2", "widgets-1", "other-widgets"])
        }
        #expect(outside?.id == project.id)
        #expect(try await database.remotePins(projectID: project.id).first?.source == .clone, "seeds outside the family stopped it")
        f_keepAlive(a)
    }

    /// R3-1, the honest reboot: one project (folder `widgets`, or `widgets-2`), one seed of that family (itself: the loop passes
    /// no other seed), nothing else of the family. The sent address is adopted (source `clone`), once, and no second clone is
    /// made. Fails with the family check refusing the project's own folder (proof row R3-1c).
    @Test(.timeLimit(.minutes(2))) func theHonestRebootIsStillAdopted() async throws {
        let address = "https://github.com/acme/widgets.git"
        for folder in ["widgets", "widgets-2"] {
            let a = try await PinFixture.make()
            let (store, database) = try makeStore()
            store.meshSelfKind = .cloud
            let project = try await addProject(store, a, name: "A", origin: address, folder: folder)
            defer { HostGitOriginPinRegistry.shared.remove(projectID: project.id) }
            let first = await store.projectMatching(remote: address)
            #expect(first?.id == project.id)
            let pin = try #require(try await database.remotePins(projectID: project.id).first, "no pin for \(folder)")
            #expect(pin.fetchURL == address && pin.source == .clone)
            #expect(await store.projectMatching(remote: address)?.id == project.id)
            #expect(try await database.remotePins(projectID: project.id).count == 1)
            #expect(store.projects.count == 1, "a second project was cloned")
            f_keepAlive(a)
        }
    }

    /// R3-1, the accepted cost. A runner that honestly holds `widgets` and `widgets-2`, cloned from two different repositories
    /// of one name before this update (both unpinned): neither gets its address now, whether the seed list names both or a
    /// device asks. Each stays matched and without a pin; the operator sees one `adopt-skipped … why=same-name-family` line per
    /// project (no address); the pins are asked for or the projects are re-seeded; and the projects' pushes are held back
    /// (`requiredPin` refuses). Fails with the family check removed (proof row R3-1d).
    @Test(.timeLimit(.minutes(2))) func twoSameNamedClonesOnARunnerAreBothSkipped() async throws {
        let mine = "https://github.com/me/widgets.git"
        let theirs = "https://github.com/other/widgets.git"
        let a = try await PinFixture.make()
        let b = try await PinFixture.make()
        let (store, database) = try makeStore()
        store.meshSelfKind = .cloud
        let first = try await addProject(store, a, name: "First", origin: mine, folder: "widgets")
        let second = try await addProject(store, b, name: "Second", origin: theirs, folder: "widgets-2")
        defer {
            HostGitOriginPinRegistry.shared.remove(projectID: first.id)
            HostGitOriginPinRegistry.shared.remove(projectID: second.id)
        }
        let capture = HostGitLogCapture()
        // The seed list [me, other]: each seed sees the other's folder.
        let one = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: mine, otherSeedFolders: ["widgets"])
        }
        let two = await HostGitNotices.$testCapture.withValue(capture) {
            await store.projectMatching(remote: theirs, otherSeedFolders: ["widgets"])
        }
        // A device asks for one of them.
        let asked = try await HostGitNotices.$testCapture.withValue(capture) {
            try await store.createProject(WireCreateProjectRequest(gitURL: mine, requestID: "r4"), senderDeviceID: "device-b")
        }
        #expect(one?.id == first.id && two?.id == second.id && asked.projectID == first.id, "a project was not matched")
        #expect(store.projects.count == 2, "a project was cloned")
        for project in [first, second] {
            #expect(try await database.remotePins(projectID: project.id).isEmpty, "a pin was adopted")
            #expect(store.originPin(for: project) == nil)
            #expect(throws: HostGitOriginPinRequired.self, "a push of a project without a pin was not held back") {
                _ = try HostGitOriginPinRules.requiredPin(for: project, action: .push)
            }
        }
        let skipped = adoptionLines(capture).filter { $0.contains("why=same-name-family") }
        #expect(skipped.count == 3, "the operator did not see one line for each request")
        #expect(skipped.contains { $0.contains(AppStore.pinLogID(first.id)) } && skipped.contains { $0.contains(AppStore.pinLogID(second.id)) })
        let leaked = capture.lines.contains {
            $0.line.contains("github.com") || $0.line.contains("widgets") || $0.line.contains("other/")
        }
        #expect(!leaked, "a log line names an address or a folder")
        f_keepAlive(a, b)
    }

    /// The name family is the folder name of the address, or that name with `-N`, N 2 or more, digits only. Fails with the
    /// suffix rule loosened (proof row R3-1e).
    @Test(.timeLimit(.minutes(2))) func theNameFamilyIsExact() {
        for name in ["widgets", "widgets-2", "widgets-10"] { #expect(AppStore.folderNameInFamily(name, of: "widgets"), "\(name)") }
        for name in ["widgets-1", "widgets-0", "widgets-", "widgets2", "widgets-2x", "gadgets", "widgets-2-2", "Widgets", ""] {
            #expect(!AppStore.folderNameInFamily(name, of: "widgets"), "\(name)")
        }
    }

    /// The fixtures remove their folders when they leave scope: keep them alive to the end of the test body.
    private func f_keepAlive(_ fixtures: PinFixture...) { withExtendedLifetime(fixtures) {} }
}

#endif

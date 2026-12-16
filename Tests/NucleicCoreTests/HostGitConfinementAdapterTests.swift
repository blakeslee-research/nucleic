#if DEBUG && !os(Windows)
import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety
@testable import NucleicCore

// Host-git confinement, round SB1, writer SB1-A: the adapter (`HostGitConfinementAdapter.swift`): the switch, what is
// governed, the request each call shape produces, and the pieces of it the app computes (the user's excludes and
// attributes files, program and signing folders, argument files, the pathspec file in the area).
//
// No helper runs here and no test touches the real home, the real data root or the real control base: every folder is
// below a fresh temporary folder, the confinement state is a test instance (never `shared`, never started by the process),
// and the switch is turned on with `HostGitConfinementSwitch.$testOverride`, never by writing a defaults domain.

private struct AdapterFixture {
    let base: String
    let project: String
    let dataRoot: String
    let gitFile: String

    init() throws {
        // The file system's own spelling (`realpath`: on a Mac `/private/var/...`). `NSString.resolvingSymlinksInPath`
        // strips the `/private`, and the fixed core (review R1-H1 (ii)) DROPS a policy root whose `realpath` is another
        // spelling than the root given: the app hands over resolved roots, so a fixture must too.
        var temporary = NSTemporaryDirectory()
        if let resolved = realpath(temporary, nil) {
            temporary = String(cString: resolved)
            free(resolved)
        }
        base = (temporary as NSString).appendingPathComponent("nucleic-tests-sb1a-\(UUID().uuidString.prefix(8))")
        project = base + "/project"
        dataRoot = base + "/data"
        gitFile = base + "/tools/usr/bin/git"
        let manager = FileManager.default
        // A git directory by git's own test (HEAD, objects, refs): the core checks the shape of a location folder.
        for folder in [project + "/.git/objects", project + "/.git/refs", dataRoot, base + "/tools/usr/bin", base + "/profile"] {
            try manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
        }
        manager.createFile(atPath: gitFile, contents: Data("#!/bin/sh\n".utf8), attributes: [.posixPermissions: 0o755])
        manager.createFile(atPath: project + "/.git/HEAD", contents: Data("ref: refs/heads/main\n".utf8))
    }

    func remove() { try? FileManager.default.removeItem(atPath: base) }

    var location: HostGitLocation {
        HostGitLocation(workTree: project, gitDirectory: project + "/.git", commonDirectory: project + "/.git",
                        isLinkedWorktree: false)
    }

    var trust: HostGitTrustSnapshot {
        HostGitTrustSnapshot(
            recordedCommonDirectories: [project + "/.git"], agentWritableRoots: [project], exemptCommonDirectories: [])
    }

    func call(
        location: HostGitLocation? = nil, setup: HostGitConfinementCall.Setup? = nil, setupFolder: String? = nil,
        verbClass: HostGitVerbClass = .read, signs: Bool = false, arguments: [String] = ["status"],
        environment: [String: String] = [:], isGit: Bool = true, exempt: Bool = false, stage: String? = nil,
        globalConfigFile: String? = nil, userPrograms: HostGitUserPrograms = .none
    ) -> HostGitConfinementCall {
        HostGitConfinementCall(
            isGit: isGit, location: location, readLocation: nil, setup: setup, setupFolder: setupFolder, stage: stage,
            verbClass: verbClass, arguments: arguments, environment: environment, signs: signs,
            userPrograms: userPrograms, gitLFSPath: nil, keepsRepositoryPrograms: exempt, trust: trust,
            workingDirectory: project, gitPath: gitFile, globalConfigFile: globalConfigFile)
    }

    /// A state of its own, started on this fixture's data root with no helper (the self-test then answers
    /// `.unavailable(.helperMissing)` at once), its roots the project.
    func startedState() async -> HostGitConfinementState {
        let state = HostGitConfinementState(settings: HostGitConfinementState.Settings())
        let roots = [project]
        await state.start(dataRoot: URL(fileURLWithPath: dataRoot), helperPath: nil, agentWritableRoots: { roots })
        _ = await state.status()
        return state
    }

    /// The module's live file facts, except that no volume is case sensitive (the temporary folder of a Linux container
    /// would answer "unknown").
    static func facts() -> HostGitConfinementFileFacts {
        var facts = HostGitConfinementFileFacts.live
        facts.caseSensitive = { _ in false }
        return facts
    }
}

@Suite("host-git confinement: the adapter", .serialized)
struct HostGitConfinementAdapterTests {
    init() {
        TestProcessGuards.install()
    }

    // MARK: the switch

    /// The switch is read in one place: with no override it is the defaults key's value (not set on a test host: off);
    /// the override turns it on or off for one task and never writes the defaults domain. Fails with `isOn` ignoring the
    /// override (every test below would then see the real domain).
    @Test(.timeLimit(.minutes(2))) func theSwitchIsOffByDefaultAndOnlyTheOverrideTurnsItOn() {
        #expect(HostGitConfinementSwitch.defaultsKey == "nucleic.hostgit.confinement")
        #expect(!HostGitConfinementSwitch.isOn)
        HostGitConfinementSwitch.$testOverride.withValue(true) { #expect(HostGitConfinementSwitch.isOn) }
        HostGitConfinementSwitch.$testOverride.withValue(false) { #expect(!HostGitConfinementSwitch.isOn) }
        #expect(!HostGitConfinementSwitch.isOn)
        #if os(macOS)
        #expect(UserDefaults.standard.object(forKey: HostGitConfinementSwitch.defaultsKey) == nil, "a test wrote the key")
        #endif
    }

    /// The argument ceiling counts the helper's prefix only with the switch on: with it off the number is what it always
    /// was. Fails with the prefix subtracted unconditionally (or never).
    @Test(.timeLimit(.minutes(2))) func theArgumentBudgetCountsTheHelperPrefixOnlyWhenTheSwitchIsOn() {
        let off = HostGitConfinementSwitch.$testOverride.withValue(false) { GitRunner.maxArguments }
        let on = HostGitConfinementSwitch.$testOverride.withValue(true) { GitRunner.maxArguments }
        #expect(off == 4096 - 1 - HostGitHardening.maxPrefixCount)
        #expect(on == off - 47)
        #expect(on == off - HostGitConfinementAdapter.helperPrefixCount)
        let items = (0..<(off + 5)).map { "p\($0)" }
        #expect(HostGitConfinementSwitch.$testOverride.withValue(false) { GitRunner.batches(items, leading: 1) }.count == 2)
        let batchesOn = HostGitConfinementSwitch.$testOverride.withValue(true) { GitRunner.batches(items, leading: 1) }
        #expect(batchesOn.allSatisfy { $0.count <= on - 1 })
    }

    /// The locale of a confined call (join round, point (d)): the classifier needs git's messages in English and nothing
    /// else. `LC_MESSAGES=C`, `LANGUAGE` dropped, and a set `LC_ALL` dissolved into the categories it stood for (it would
    /// override `LC_MESSAGES`), so a user's character classes, collation and formats still apply. `LANG` is untouched.
    /// Fails with the old pin (`LC_ALL` kept, or `LC_ALL=C` for every call).
    @Test(.timeLimit(.minutes(2))) func aConfinedCallsMessagesAreEnglishAndNothingElseOfTheLocaleChanges() {
        var plain: [String: String] = ["LANG": "de_DE.UTF-8", "HOME": "/h"]
        GitRunner.pinConfinedMessageLocale(&plain)
        #expect(plain == ["LANG": "de_DE.UTF-8", "HOME": "/h", "LC_MESSAGES": "C"], "\(plain)")

        var withAll: [String: String] = ["LC_ALL": "fr_FR.UTF-8", "LANGUAGE": "fr:de", "LC_MESSAGES": "fr_FR.UTF-8", "PATH": "/bin"]
        GitRunner.pinConfinedMessageLocale(&withAll)
        #expect(withAll["LC_ALL"] == nil && withAll["LANGUAGE"] == nil && withAll["LC_MESSAGES"] == "C")
        for category in ["LC_CTYPE", "LC_COLLATE", "LC_NUMERIC", "LC_MONETARY", "LC_TIME"] {
            #expect(withAll[category] == "fr_FR.UTF-8", "\(category) keeps the user's locale")
        }
        #expect(withAll["PATH"] == "/bin")

        var emptyAll: [String: String] = ["LC_ALL": ""]
        GitRunner.pinConfinedMessageLocale(&emptyAll)
        #expect(emptyAll == ["LC_MESSAGES": "C"])
    }

    /// What `classify` is given as standard error (join round, point (d); review M2): everything captured, a killed call's
    /// partial output included; a capture that DROPPED part of the stream (a call that drains past its limit keeps only its
    /// first `limit` bytes) becomes the first 128 KiB and a filler, always over the classifier's 256 KiB bound, so that a
    /// failed call whose refusal was in the dropped tail reads as a refusal inside, never clean. Fails with the whole string
    /// passed on (the classifier reads a short head with no refusal as clean) or with the filler too short.
    @Test(.timeLimit(.minutes(2))) func theClassifierIsToldWhenTheCaptureDroppedPartOfStandardError() throws {
        let whole = "warning: LF will be replaced\nfatal: cannot create 'x': Operation not permitted\n"
        // Nothing dropped: as captured.
        #expect(GitRunner.confinedStderr(whole, overflowed: false, keptBytes: whole.utf8.count, limit: 1 << 26) == whole)
        // Another stream overflowed, this one kept little: as captured.
        #expect(GitRunner.confinedStderr(whole, overflowed: true, keptBytes: whole.utf8.count, limit: 1 << 26) == whole)
        // This stream stopped at its limit: head and filler, longer than the classifier's bound, the head's lines intact.
        let head = (0..<4000).map { "warning: line \($0)\n" }.joined()
        let limit = 1 << 26
        let dropped = GitRunner.confinedStderr(head, overflowed: true, keptBytes: limit - 10, limit: limit)
        #expect(dropped.utf8.count > 256 * 1024)
        #expect(dropped.hasPrefix("warning: line 0\n"))
        #expect(dropped.hasSuffix("cut here)\n"))
        #expect(!dropped.contains("Operation not permitted"))
        // Short captured text, stream at its limit (a test's tiny limit): the filler alone is over the bound.
        let tiny = GitRunner.confinedStderr("error: x\n", overflowed: true, keptBytes: 9, limit: 9)
        #expect(tiny.utf8.count > 256 * 1024 && tiny.hasPrefix("error: x\n"))
    }

    /// `start` with the switch off does nothing at all: no folder under the data root, no helper looked for, no self-test
    /// (the state stays `.pending`, no compile, no test run). Fails with `start` ignoring the switch.
    @Test(.timeLimit(.minutes(2))) func startDoesNothingWhileTheSwitchIsOff() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = HostGitConfinementState(settings: HostGitConfinementState.Settings())
        try await HostGitConfinementAdapter.$testState.withValue(state) {
            try await HostGitConfinementSwitch.$testOverride.withValue(false) {
                await HostGitConfinementAdapter.start(dataRoot: URL(fileURLWithPath: fixture.dataRoot))
            }
        }
        #expect(await state.status() == .pending)
        #expect(await state.selfTestCount == 0)
        #expect(await state.compileCount == 0)
        #expect(state.roots() == HostGitConfinementRoots(policyPaths: []))
        let entries = try FileManager.default.contentsOfDirectory(atPath: fixture.dataRoot)
        #expect(entries.isEmpty, "the switch is off but the data root holds \(entries)")
    }

    /// With the switch on, `start` installs the root source (the trust's agent-writable roots), looks for the helper and
    /// runs the self-test: with no helper beside a test host the state answers `.unavailable(.helperMissing)`, and
    /// `roots()` is the trust's roots. Fails with `start` not passing the root source.
    @Test(.timeLimit(.minutes(2))) func startWithTheSwitchOnInstallsTheRootsAndTheSelfTest() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = HostGitConfinementState(settings: HostGitConfinementState.Settings())
        try await HostGitTrust.$override.withValue(fixture.trust) {
            try await HostGitConfinementAdapter.$testState.withValue(state) {
                try await HostGitConfinementSwitch.$testOverride.withValue(true) {
                    try await HostGitConfinementAdapter.$testHelperPath.withValue(nil) {
                        await HostGitConfinementAdapter.start(dataRoot: URL(fileURLWithPath: fixture.dataRoot))
                    }
                }
            }
            #expect(state.roots() == HostGitConfinementRoots(policyPaths: [fixture.project]))
        }
        #expect(await state.selfTestCount == 1)
        let status = await state.status()
        #expect(status == .unavailable(.helperMissing) || status == .available, "\(status)")
    }

    // MARK: what is governed

    /// The caller's predicate: a located call of a project the pin governs, or a set-up the no-location rule placed inside
    /// a root; never `gh`, never an exempt location, never a location outside every root. Fails with `governed` answering
    /// true for an exempt location (the pin's predicate dropped).
    @Test(.timeLimit(.minutes(2))) func governedCallsAreTheLocatedOnesInsideARootAndTheSetUps() throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        HostGitTrust.$override.withValue(fixture.trust) {
            #expect(HostGitConfinementAdapter.governed(fixture.call(location: fixture.location)))
            #expect(!HostGitConfinementAdapter.governed(fixture.call(location: fixture.location, exempt: true)))
            #expect(!HostGitConfinementAdapter.governed(fixture.call(location: fixture.location, isGit: false)))
            #expect(HostGitConfinementAdapter.governed(fixture.call(setup: .clone, setupFolder: fixture.project)))
            #expect(HostGitConfinementAdapter.governed(fixture.call(setup: .initialise, setupFolder: fixture.project)))
            #expect(!HostGitConfinementAdapter.governed(fixture.call(setup: .clone, isGit: false)))
            #expect(!HostGitConfinementAdapter.governed(fixture.call()), "no location and no set-up")
            let outside = HostGitLocation(
                workTree: fixture.base + "/elsewhere", gitDirectory: fixture.base + "/elsewhere/.git",
                commonDirectory: fixture.base + "/elsewhere/.git", isLinkedWorktree: false)
            #expect(!HostGitConfinementAdapter.governed(fixture.call(location: outside)))
        }
    }

    /// The module's call kind of each shape (SBP rule 3): set-up `S` and `C`, a network verb `N`, a signed commit `G`,
    /// everything else `L`; a set-up wins over its verb class. Fails with `signs` ignored.
    @Test(.timeLimit(.minutes(2))) func theCallKindOfEachShape() throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let adapter = HostGitConfinementAdapter.self
        #expect(adapter.callKind(fixture.call(location: fixture.location, verbClass: .read)) == .local)
        #expect(adapter.callKind(fixture.call(location: fixture.location, verbClass: .hookFiring)) == .local)
        #expect(adapter.callKind(fixture.call(location: fixture.location, verbClass: .network)) == .network)
        #expect(adapter.callKind(fixture.call(location: fixture.location, verbClass: .hookFiring, signs: true)) == .signing)
        #expect(adapter.callKind(fixture.call(setup: .clone, verbClass: .network)) == .clone)
        #expect(adapter.callKind(fixture.call(setup: .initialise, verbClass: .hookFiring, signs: true)) == .initialise)
    }

    /// The lease key of each class (supervisor's ruling): L, G, N (and K, which has no call shape before SB2) lease by the
    /// location's common directory; S and C by the STAGE path of the call, never the set-up folder; a set-up with no staging
    /// folder has no key (the call is then unavailable); no location and no set-up: none. Fails with the key taken from the
    /// work tree or, for a set-up, from the folder above it.
    @Test(.timeLimit(.minutes(2))) func theLeaseKeyOfEachClass() throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let common = fixture.project + "/.git"
        let adapter = HostGitConfinementAdapter.self
        #expect(adapter.leaseKey(fixture.call(location: fixture.location, verbClass: .read)) == common, "L")
        #expect(adapter.leaseKey(fixture.call(location: fixture.location, verbClass: .hookFiring, signs: true)) == common, "G")
        #expect(adapter.leaseKey(fixture.call(location: fixture.location, verbClass: .network)) == common, "N")
        #expect(adapter.leaseKey(fixture.call(setup: .clone, setupFolder: "/x", stage: "/data/host-git/staging/c")) == "/data/host-git/staging/c", "C")
        #expect(adapter.leaseKey(fixture.call(setup: .initialise, setupFolder: "/x", stage: "/data/host-git/staging/i")) == "/data/host-git/staging/i", "S")
        #expect(adapter.leaseKey(fixture.call(setup: .clone, setupFolder: "/x")) == nil, "a set-up with no staging folder")
        #expect(adapter.leaseKey(fixture.call()) == nil)
    }

    // MARK: the request

    /// The request carries what the call is, with the roots the state gave and the area the pool leased: the same
    /// instance, no root of the adapter's own. Fails with the request holding other roots, a missing area or the
    /// working directory dropped.
    @Test(.timeLimit(.minutes(2))) func theRequestCarriesTheStatesRootsAndTheLeasedArea() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = await fixture.startedState()
        let area = try #require(state.leaseArea(repository: fixture.project + "/.git"))
        defer { area.release() }
        let environment = ["GIT_EXEC_PATH": fixture.base + "/tools/usr/libexec/git-core", "GIT_INDEX_FILE": fixture.dataRoot + "/host-git/index/x"]
        let call = fixture.call(location: fixture.location, verbClass: .hookFiring, environment: environment)
        let request = HostGitConfinementAdapter.request(
            call, switchOn: true, roots: state.roots(), area: area, dataRoot: URL(fileURLWithPath: fixture.dataRoot))
        #expect(request.switchOn)
        #expect(request.roots == state.roots())
        #expect(request.area === area)
        #expect(request.commonDirectory == fixture.project + "/.git")
        #expect(request.gitDirectory == fixture.project + "/.git")
        #expect(request.workTree == fixture.project)
        #expect(request.workingDirectory == fixture.project)
        #expect(request.gitExecutable == fixture.gitFile)
        #expect(request.gitExecPath == environment["GIT_EXEC_PATH"])
        #expect(request.indexCopy == environment["GIT_INDEX_FILE"])
        #expect(request.profileFolder == fixture.dataRoot + "/host-git", "no profile: the data folder stands in")
        #expect(request.knownHostsFiles.isEmpty, "round SB1 passes none")
        #expect(request.signingReads.isEmpty)
        #expect(request.stage == nil)
        #expect(request.callKind == .local)
    }

    /// A set-up has no repository: no directory, no work tree, the staging folder as `stage`, and the call kind of the
    /// set-up. Fails with a location invented for it.
    @Test(.timeLimit(.minutes(2))) func aSetUpHasNoLocationAndItsStage() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = await fixture.startedState()
        let request = HostGitConfinementAdapter.request(
            fixture.call(setup: .clone, setupFolder: fixture.project, verbClass: .network, stage: fixture.dataRoot + "/host-git/staging/c"),
            switchOn: true, roots: state.roots(), area: nil, dataRoot: URL(fileURLWithPath: fixture.dataRoot))
        #expect(request.callKind == .clone)
        #expect(request.commonDirectory == nil && request.gitDirectory == nil && request.workTree == nil)
        #expect(request.stage == fixture.dataRoot + "/host-git/staging/c")
        #expect(request.area == nil)
    }

    /// With the switch off the request says so and the module answers `.off`; the adapter adds nothing. With it on and a
    /// location in none of the roots, the module refuses (`.locationOutsideRoots`), the adapter never runs it unprotected.
    /// Fails with `switchOn` hard-wired.
    @Test(.timeLimit(.minutes(2))) func theModuleDecidesFromTheRequestAndTheSwitchIsHonoured() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = await fixture.startedState()
        let area = try #require(state.leaseArea(repository: fixture.project + "/.git"))
        defer { area.release() }
        let dataRoot = URL(fileURLWithPath: fixture.dataRoot)
        try await HostGitTrust.$override.withValue(fixture.trust) {
            try await HostGitConfinementFileFacts.$testFileFacts.withValue(AdapterFixture.facts()) {
                let call = fixture.call(location: fixture.location, verbClass: .hookFiring)
                let off = HostGitConfinementAdapter.request(
                    call, switchOn: false, roots: state.roots(), area: area, dataRoot: dataRoot)
                #expect(HostGitConfinement.decide(off, status: .available) == .off)
                let on = HostGitConfinementAdapter.request(
                    call, switchOn: true, roots: state.roots(), area: area, dataRoot: dataRoot)
                guard case .confined(let plan) = HostGitConfinement.decide(on, status: .available) else {
                    Issue.record("not confined: \(HostGitConfinement.decide(on, status: .available))")
                    return
                }
                #expect(plan.profileClass == .local)
                // What the runner hands `classify` (join round, (d)): a failed call whose stderr is complete and holds no
                // refusal is clean; the same call whose capture dropped a tail reads as a refusal inside (the safe side).
                let complete = "warning: LF will be replaced\n"
                let completeText = GitRunner.confinedStderr(complete, overflowed: false, keptBytes: 28, limit: 1 << 26)
                #expect(HostGitConfinement.classify(status: 1, stderr: completeText, statusByte: nil, plan: plan) == .clean)
                let droppedText = GitRunner.confinedStderr(complete, overflowed: true, keptBytes: 1 << 26, limit: 1 << 26)
                if case .refusedInsideLocation = HostGitConfinement.classify(
                    status: 1, stderr: droppedText, statusByte: nil, plan: plan) {
                } else {
                    Issue.record("a capture that dropped its tail was read as clean")
                }
                let wrapped = HostGitConfinement.wrap(
                    executable: fixture.gitFile, arguments: ["status"], environment: [:], plan: plan,
                    helperPath: fixture.base + "/helper")
                #expect(wrapped.arguments.count == HostGitConfinementAdapter.helperPrefixCount + 1,
                        "the budget's prefix is the helper's real prefix")
                #expect(wrapped.executable == fixture.base + "/helper")
                #expect(wrapped.environment["TMPDIR"] == area.path + "/tmp")
                // The call's folders lie in no policy root: refused, never confined with the adapter's own roots.
                let elsewhere = HostGitLocation(
                    workTree: fixture.base + "/profile", gitDirectory: fixture.base + "/profile",
                    commonDirectory: fixture.base + "/profile", isLinkedWorktree: false)
                let outside = HostGitConfinementAdapter.request(
                    fixture.call(location: elsewhere, verbClass: .hookFiring), switchOn: true, roots: state.roots(),
                    area: area, dataRoot: dataRoot)
                // The adapter's own predicate says "not governed" for a location outside every root: the module then runs it
                // as before (the runner never leases an area for it). Were the caller to say "governed" anyway, the module
                // refuses: it never confines with roots the adapter made up.
                #expect(HostGitConfinement.decide(outside, status: .available) == .notGoverned)
                let insisting = HostGitConfinementRequest(
                    switchOn: true, governed: true, callKind: outside.callKind, roots: outside.roots,
                    commonDirectory: outside.commonDirectory, gitDirectory: outside.gitDirectory,
                    workTree: outside.workTree, workingDirectory: outside.workingDirectory,
                    profileFolder: outside.profileFolder, gitExecutable: outside.gitExecutable,
                    gitExecPath: outside.gitExecPath, programFolders: outside.programFolders, readFiles: outside.readFiles,
                    argumentFiles: outside.argumentFiles, signingReads: outside.signingReads,
                    knownHostsFiles: outside.knownHostsFiles, indexCopy: outside.indexCopy, stage: outside.stage,
                    area: area)
                // Refused, whichever of the module's checks (the folders, the area's repository) speaks first.
                if case .unavailable = HostGitConfinement.decide(insisting, status: .available) {
                } else {
                    Issue.record("a location outside every root was confined: \(HostGitConfinement.decide(insisting, status: .available))")
                }
                // No area: refused with the scratch reason.
                let noArea = HostGitConfinementAdapter.request(
                    call, switchOn: true, roots: state.roots(), area: nil, dataRoot: dataRoot)
                #expect(HostGitConfinement.decide(noArea, status: .available) == .unavailable(.scratchUnavailable))
            }
        }
    }

    // MARK: the user's excludes and attributes files (R8)

    /// The XDG defaults are read files when the user names none: `$XDG_CONFIG_HOME/git/ignore` and `…/attributes`, else
    /// the same under `$HOME/.config`. Fails with the defaults dropped.
    @Test(.timeLimit(.minutes(2))) func theXDGDefaultsAreReadFilesWhenUnset() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = await fixture.startedState()
        let dataRoot = URL(fileURLWithPath: fixture.dataRoot)
        func readFiles(_ environment: [String: String]) -> [String] {
            HostGitReadRepository.$testUserFileEnvironment.withValue(environment) {
                HostGitConfinementAdapter.request(
                    fixture.call(location: fixture.location), switchOn: true, roots: state.roots(), area: nil,
                    dataRoot: dataRoot).readFiles
            }
        }
        #expect(readFiles(["XDG_CONFIG_HOME": "/xdg"]) == ["/xdg/git/ignore", "/xdg/git/attributes"])
        #expect(readFiles(["HOME": "/home/u"]) == ["/home/u/.config/git/ignore", "/home/u/.config/git/attributes"])
        #expect(readFiles([:]).isEmpty)
    }

    /// A rendered global config names the user's two files explicitly; those (not the defaults) are the read files, and
    /// only absolute values count. Fails with the value read unescaped or a relative value accepted.
    @Test(.timeLimit(.minutes(2))) func theUsersNamedFilesComeFromTheGlobalConfig() async throws {
        let text = """
        [core]
        \texcludesfile = "/Users/u/.config/we\\"ird/ignore"
        [core]
        \tattributesfile = "/Users/u/attr"
        [user]
        \tname = "x"
        """
        let files = HostGitConfinementAdapter.userFiles(inGlobalConfig: text)
        #expect(files.excludes == "/Users/u/.config/we\"ird/ignore")
        #expect(files.attributes == "/Users/u/attr")
        let relative = HostGitConfinementAdapter.userFiles(
            inGlobalConfig: "[core]\n\texcludesfile = \"ignore\"\n[core]\n\tattributesfile = \"\"\n")
        #expect(relative.excludes == nil && relative.attributes == nil)
        let notQuoted = HostGitConfinementAdapter.userFiles(inGlobalConfig: "[core]\n\texcludesfile = /raw\n")
        #expect(notQuoted.excludes == nil)

        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let global = fixture.base + "/profile/global"
        try text.write(toFile: global, atomically: true, encoding: .utf8)
        let state = await fixture.startedState()
        let request = HostGitReadRepository.$testUserFileEnvironment.withValue(["HOME": "/home/u"]) {
            HostGitConfinementAdapter.request(
                fixture.call(location: fixture.location, globalConfigFile: global), switchOn: true, roots: state.roots(),
                area: nil, dataRoot: URL(fileURLWithPath: fixture.dataRoot))
        }
        #expect(request.readFiles == ["/Users/u/.config/we\"ird/ignore", "/Users/u/attr"])
    }

    // MARK: programs and signing

    /// The user's programs give their folders (an absolute first word, `~/` expanded); a name looked up on `PATH` and a
    /// shell snippet give none. Fails with a snippet's first word taken as a path.
    @Test(.timeLimit(.minutes(2))) func programFoldersComeFromAbsoluteProgramPaths() {
        var programs = HostGitUserPrograms.none
        programs.credentialHelpers = [
            HostGitKeyValue(key: "credential.helper", value: "/Users/u/bin/git-credential-x --flag"),
            HostGitKeyValue(key: "credential.helper", value: "osxkeychain"),
            HostGitKeyValue(key: "credential.helper", value: "!f() { echo; }; f"),
        ]
        programs.sshCommand = "/Users/u/.local/bin/ssh -i /Users/u/key"
        programs.lfsFilter = [HostGitKeyValue(key: "filter.lfs.smudge", value: "git-lfs smudge -- %f")]
        programs.signing = [
            HostGitKeyValue(key: "gpg.ssh.program", value: "/opt/signers/op-ssh-sign"),
            HostGitKeyValue(key: "user.signingkey", value: "/Users/u/.ssh/id.pub"),
        ]
        let folders = HostGitConfinementAdapter.programFolders(programs, gitLFSPath: "/opt/homebrew/bin/git-lfs")
        #expect(folders == ["/Users/u/bin", "/Users/u/.local/bin", "/opt/signers", "/opt/homebrew/bin"])
        #expect(HostGitConfinementAdapter.programFolder(of: "ssh") == nil)
        #expect(HostGitConfinementAdapter.programFolder(of: "!sh -c x") == nil)
    }

    /// A signed call's reads are the key file's and the allowed-signers file's folders (a key given as text is none); an
    /// unsigned call has none. Fails with `signingReads` filled for an unsigned call or a key literal taken as a folder.
    @Test(.timeLimit(.minutes(2))) func signingReadsAreTheKeyAndAllowedSignersFoldersOfASignedCallOnly() async throws {
        var programs = HostGitUserPrograms.none
        programs.signing = [
            HostGitKeyValue(key: "user.signingKey", value: "/Users/u/.ssh/id_ed25519.pub"),
            HostGitKeyValue(key: "gpg.ssh.allowedSignersFile", value: "/Users/u/.config/git/signers"),
            HostGitKeyValue(key: "gpg.format", value: "ssh"),
        ]
        #expect(HostGitConfinementAdapter.signingReads(programs) == ["/Users/u/.ssh", "/Users/u/.config/git"])
        programs.signing = [HostGitKeyValue(key: "user.signingkey", value: "key::ssh-ed25519 AAAA")]
        #expect(HostGitConfinementAdapter.signingReads(programs).isEmpty)

        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        var signed = HostGitUserPrograms.none
        signed.signing = [HostGitKeyValue(key: "user.signingkey", value: "/Users/u/.ssh/id.pub")]
        let state = await fixture.startedState()
        let dataRoot = URL(fileURLWithPath: fixture.dataRoot)
        let on = HostGitConfinementAdapter.request(
            fixture.call(location: fixture.location, verbClass: .hookFiring, signs: true, userPrograms: signed),
            switchOn: true, roots: state.roots(), area: nil, dataRoot: dataRoot)
        let off = HostGitConfinementAdapter.request(
            fixture.call(location: fixture.location, verbClass: .hookFiring, signs: false, userPrograms: signed),
            switchOn: true, roots: state.roots(), area: nil, dataRoot: dataRoot)
        #expect(on.callKind == .signing && on.signingReads == ["/Users/u/.ssh"])
        #expect(off.callKind == .local && off.signingReads.isEmpty)
    }

    // MARK: argument files

    /// The files the app names for git are found in the prepared argv: a pathspec file, a message file of the verbs that
    /// take one, a bundle's file, a patch. A `-F` of another verb (`grep -F`) is not one; a relative path and everything
    /// after `--` are not. Fails with `grep -F /pattern` taken as a file.
    @Test(.timeLimit(.minutes(2))) func argumentFilesAreFoundByVerbAndForm() {
        let files = HostGitConfinementAdapter.argumentFiles(in:)
        #expect(files(["-c", "core.x=/no", "add", "-N", "--pathspec-from-file=/tmp/p", "--pathspec-file-nul"]) == ["/tmp/p"])
        #expect(files(["add", "--pathspec-from-file", "/tmp/q"]) == ["/tmp/q"])
        #expect(files(["commit", "-F", "/tmp/m"]) == ["/tmp/m"])
        #expect(files(["tag", "-a", "v1", "--file=/tmp/t"]) == ["/tmp/t"])
        #expect(files(["grep", "-F", "/pattern"]).isEmpty)
        #expect(files(["bundle", "create", "/tmp/b.bundle", "--end-of-options", "main"]) == ["/tmp/b.bundle"])
        #expect(files(["bundle", "verify", "/tmp/b.bundle"]) == ["/tmp/b.bundle"])
        #expect(files(["-C", "/some/dir", "apply", "--3way", "/tmp/x.patch"]) == ["/tmp/x.patch"])
        #expect(files(["commit", "-F", "relative.txt"]).isEmpty)
        #expect(files(["add", "--", "/abs/path"]).isEmpty)
        #expect(files(["status"]).isEmpty)
        #expect(files([]).isEmpty)
    }

    /// The pathspec file written into an area: exclusive create (a second call makes another file, never the same), mode
    /// 0600, inside the area's `args` folder, content as given, and an area that is gone gives nil. Fails with the file
    /// written outside the area or with `O_EXCL` dropped (the name is random, so this is the guard: no overwrite).
    @Test(.timeLimit(.minutes(2))) func theArgumentFileIsWrittenIntoTheAreaWithExclusiveCreate() async throws {
        let fixture = try AdapterFixture()
        defer { fixture.remove() }
        let state = await fixture.startedState()
        let area = try #require(state.leaseArea(repository: fixture.project + "/.git"))
        let contents = Data("a b\u{0}c\nd".utf8)
        let first = try #require(HostGitConfinementAdapter.writeArgumentFile(contents, named: "pathspec", in: area))
        let second = try #require(HostGitConfinementAdapter.writeArgumentFile(contents, named: "pathspec", in: area))
        #expect(first != second)
        #expect(first.hasPrefix(area.argumentsFolder + "/pathspec-"))
        #expect(try Data(contentsOf: URL(fileURLWithPath: first)) == contents)
        var info = stat()
        #expect(lstat(first, &info) == 0 && info.st_mode & 0o777 == 0o600 && info.st_mode & S_IFMT == S_IFREG)
        #expect(HostGitConfinementAdapter.writeArgumentFile(Data(), named: "empty", in: area) != nil)
        area.release()
        // Emptied by the release: the files are gone, so no later call can read what an earlier one wrote.
        #expect(!FileManager.default.fileExists(atPath: first))
        #expect(!FileManager.default.fileExists(atPath: second))
    }
}
#endif

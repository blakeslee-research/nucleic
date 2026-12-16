import Foundation
import Testing

@_spi(HostSafety) @testable import HydrangeaHostSafety

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A file system described in memory, for the pure suites: `HostGitConfinementFileFacts` answers from it, and every
/// question is recorded (`asked`), so a test can prove that a decision touched nothing.
final class ConfinementFakeFiles: @unchecked Sendable {
    private let lock = NSLock()
    /// Path → what `lstat` sees. A folder or file not listed is missing.
    var kinds: [String: HostGitConfinementFileFacts.Kind] = [:]
    /// Path → resolved path, for links (an existing entry not listed resolves to itself).
    var links: [String: String] = [:]
    /// Path → `pathconf(_PC_CASE_SENSITIVE)` (default: not sensitive).
    var caseAnswers: [String: Bool?] = [:]
    private(set) var asked: [String] = []

    func record(_ path: String) {
        lock.lock()
        asked.append(path)
        lock.unlock()
    }

    func add(folders: [String]) {
        for folder in folders {
            var path = folder
            while true {
                if kinds[path] == nil { kinds[path] = .directory }
                guard let parent = HostGitConfinementPaths.parent(path) else { break }
                path = parent
            }
        }
    }

    func add(file: String) {
        if let parent = HostGitConfinementPaths.parent(file) { add(folders: [parent]) }
        kinds[file] = .regular
    }

    var facts: HostGitConfinementFileFacts {
        HostGitConfinementFileFacts(
            realpath: { [self] path in
                record(path)
                guard HostGitConfinementPaths.isValidValue(path) else { return nil }
                if let target = links[path] { return target }
                // A link anywhere above: resolve the longest linked prefix.
                for (link, target) in links where HostGitConfinementPaths.isStrictlyInside(path, root: link) {
                    let rest = String(decoding: Array(path.utf8).dropFirst(link.utf8.count), as: UTF8.self)
                    return target + rest
                }
                guard let kind = kinds[path], kind != .missing, kind != .link else { return nil }
                return path
            },
            kind: { [self] path in
                record(path)
                if links[path] != nil { return .link }
                return kinds[path] ?? .missing
            },
            caseSensitive: { [self] path in
                record(path)
                if let answer = caseAnswers[path] { return answer }
                return false
            })
    }
}

/// The standard layout of the pure suites: a project `P` (the policy root) with its `.git`, a data folder under the home
/// holding the profile folder `S`, the index-copy folder, the staging folder, and a leased area.
struct ConfinementLayout {
    let files = ConfinementFakeFiles()
    let project = "/Users/u/P"
    var common: String { project + "/.git" }
    let data = "/Users/u/Data"
    var hostGit: String { data + "/host-git" }
    var profile: String { hostGit + "/profiles/abc" }
    let git = "/Applications/Xcode.app/Contents/Developer/usr/bin/git"
    let gitPrefix = "/Applications/Xcode.app/Contents/Developer/usr"
    var key: String { HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: common) }
    var areaPath: String { hostGit + "/confine/" + key + "/L-0" }
    var freshPath: String { hostGit + "/confine/" + key + "/L-f1" }

    init() {
        files.add(folders: [
            project + "/.git", profile, hostGit + "/index", hostGit + "/staging", git.replacingOccurrences(of: "/git", with: ""),
        ])
        files.add(file: git)
        files.add(folders: [areaPath + "/tmp", freshPath + "/tmp", freshPath + "/args"])
    }

    func area(key: String? = nil, path: String? = nil) -> HostGitConfinementArea {
        HostGitConfinementArea(
            path: path ?? areaPath, freshPath: freshPath, hostGitFolder: hostGit, repositoryKey: key ?? self.key,
            pool: nil, lease: nil)
    }

    func request(
        switchOn: Bool = true, governed: Bool = true, kind: HostGitConfinementCallKind = .local,
        roots: [String]? = nil, gitDirectory: String? = "default", commonDirectory: String? = "default",
        workTree: String? = "default", workingDirectory: String? = nil, profileFolder: String? = nil,
        gitExecutable: String? = nil, gitExecPath: String? = nil, programFolders: [String] = [],
        readFiles: [String] = [], argumentFiles: [String] = [], signingReads: [String] = [],
        knownHostsFiles: [String] = [], indexCopy: String? = nil, stage: String? = nil,
        area: HostGitConfinementArea?? = .none
    ) -> HostGitConfinementRequest {
        HostGitConfinementRequest(
            switchOn: switchOn, governed: governed, callKind: kind,
            roots: HostGitConfinementRoots(policyPaths: roots ?? [project]),
            commonDirectory: commonDirectory == "default" ? common : commonDirectory,
            gitDirectory: gitDirectory == "default" ? common : gitDirectory,
            workTree: workTree == "default" ? project : workTree,
            workingDirectory: workingDirectory ?? project, profileFolder: profileFolder ?? profile,
            gitExecutable: gitExecutable ?? git, gitExecPath: gitExecPath, programFolders: programFolders,
            readFiles: readFiles, argumentFiles: argumentFiles, signingReads: signingReads,
            knownHostsFiles: knownHostsFiles, indexCopy: indexCopy, stage: stage,
            area: area ?? self.area())
    }

    func decide(_ request: HostGitConfinementRequest, status: HostGitConfinementStatus = .available)
        -> HostGitConfinementDecision
    {
        HostGitConfinementFileFacts.$testFileFacts.withValue(files.facts) {
            HostGitConfinement.decide(request, status: status)
        }
    }

    func plan(_ request: HostGitConfinementRequest) -> HostGitConfinementPlan? {
        if case .confined(let plan) = decide(request) { return plan }
        return nil
    }
}

extension HostGitConfinementPlan {
    func value(_ key: String) -> String {
        values[HostGitConfinementKey.all.firstIndex(of: key)!]
    }

    func values(prefix: String) -> [String] {
        zip(HostGitConfinementKey.all, values).filter { $0.0.hasPrefix(prefix) }.map(\.1)
    }
}

@Suite("HostGitConfinement plan")
struct HostGitConfinementPlanTests {
    // MARK: rules 1 to 4

    @Test func theSwitchOffDecidesOffAndTouchesNothing() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(switchOn: false)) == .off)
        #expect(layout.decide(layout.request(switchOn: false), status: .unavailable(.helperMissing)) == .off)
        #expect(layout.decide(layout.request(switchOn: false, area: .some(nil))) == .off)
        #expect(layout.files.asked.isEmpty)
    }

    @Test func aCallThatIsNotGovernedIsNotConfined() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(governed: false)) == .notGoverned)
        #expect(layout.files.asked.isEmpty)
    }

    @Test func aGovernedCallInsideARootIsConfined() {
        let layout = ConfinementLayout()
        guard case .confined(let plan) = layout.decide(layout.request()) else {
            Issue.record("not confined")
            return
        }
        #expect(plan.profileClass == .local)
        #expect(plan.values(prefix: "RW") == [layout.project] + Array(repeating: layout.areaPath, count: 7))
    }

    @Test func theStatusDecidesBeforeThePlan() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(), status: .pending) == .unavailable(.selfTestPending))
        for reason in HostGitConfinementUnavailable.allCases {
            #expect(layout.decide(layout.request(), status: .unavailable(reason)) == .unavailable(reason))
        }
    }

    @Test func noAreaOrAReleasedAreaIsUnavailable() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(area: .some(nil))) == .unavailable(.scratchUnavailable))
        let area = layout.area()
        area.release()
        #expect(layout.decide(layout.request(area: .some(area))) == .unavailable(.scratchUnavailable))
    }

    @Test func anAreaLeasedForAnotherRepositoryIsRefused() {
        let layout = ConfinementLayout()
        let other = HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: "/Users/u/Other/.git")
        #expect(layout.decide(layout.request(area: .some(layout.area(key: other))))
            == .unavailable(.scratchUnavailable))
        // The self-test's folder (no repository) is never a repository's area either.
        let none = HostGitConfinementArea(
            path: layout.areaPath, freshPath: layout.freshPath, hostGitFolder: layout.hostGit, repositoryKey: nil,
            pool: nil, lease: nil)
        #expect(layout.decide(layout.request(area: .some(none))) == .unavailable(.scratchUnavailable))
    }

    /// Fix round 1 (R1-L1): the same-repository check never depends on the request naming its common directory. A
    /// located class without one is refused; init and clone take only an area leased for their own stage.
    @Test func everyAreaIsCheckedForItsRepositoryOrStage() {
        let layout = ConfinementLayout()
        let other = layout.area(key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: "/Users/u/Other/.git"))
        // The reviewer's probe B2: git directory and work tree only, another repository's area.
        #expect(layout.decide(layout.request(commonDirectory: nil, area: .some(other))) == .unavailable(.locationOutsideRoots))
        // ... and its own area does not help: the common directory is required.
        #expect(layout.decide(layout.request(commonDirectory: nil)) == .unavailable(.locationOutsideRoots))
        // The control B1: with the common directory, another repository's area is refused, its own accepted.
        #expect(layout.decide(layout.request(area: .some(other))) == .unavailable(.scratchUnavailable))
        #expect(layout.plan(layout.request()) != nil)
        // Init and clone: an area of the repository's key, or of another stage, is refused; the stage's own works.
        let stage = layout.hostGit + "/staging/call1"
        let otherStage = layout.area(
            key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: layout.hostGit + "/staging/call2"))
        let ownStage = layout.area(key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: stage))
        for kind in [HostGitConfinementCallKind.initialise, .clone] {
            #expect(layout.decide(layout.request(kind: kind, stage: stage)) == .unavailable(.scratchUnavailable))
            #expect(layout.decide(layout.request(kind: kind, stage: stage, area: .some(otherStage)))
                == .unavailable(.scratchUnavailable))
            #expect(layout.plan(layout.request(kind: kind, stage: stage, area: .some(ownStage))) != nil)
        }
    }

    @Test func anAreaOutsideTheDataFoldersConfineTreeIsRefused() {
        let layout = ConfinementLayout()
        let stray = layout.area(path: layout.project + "/scratch")
        #expect(layout.decide(layout.request(area: .some(stray))) == .unavailable(.scratchUnavailable))
    }

    @Test func aDataFolderInsideAPolicyRootIsRefused() {
        let layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u"])
        #expect(layout.decide(layout.request(roots: [layout.project, "/Users/u"])) == .unavailable(.scratchUnavailable))
    }

    // MARK: rule 5: the class

    @Test func eachCallKindHasItsClass() {
        let layout = ConfinementLayout()
        layout.files.add(file: layout.hostGit + "/settings-copy")
        let stage = layout.hostGit + "/staging/call1"
        let cases: [(HostGitConfinementCallKind, HostGitConfinementClass, String?)] = [
            (.local, .local, nil), (.signing, .signing, nil), (.network, .network, nil),
            (.configCopy(operand: layout.hostGit + "/settings-copy"), .configCopy, nil),
            (.initialise, .initialise, stage), (.clone, .clone, stage),
        ]
        for (kind, expected, stage) in cases {
            // Fix round 1 (R1-L1): init and clone use an area leased for their stage.
            let area = stage.map { layout.area(key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: $0)) }
            let plan = layout.plan(layout.request(kind: kind, stage: stage, area: area.map { .some($0) } ?? .none))
            #expect(plan?.profileClass == expected, "\(kind)")
        }
    }

    // MARK: rule 6: writable roots

    @Test func theWritableRootsOfEachLayout() {
        // Main checkout: the project.
        var layout = ConfinementLayout()
        #expect(layout.plan(layout.request())?.values(prefix: "RW").first == layout.project)

        // A chat worktree under the project: still the project alone.
        layout = ConfinementLayout()
        let worktree = layout.project + "/.agent/worktrees/w1"
        let admin = layout.common + "/worktrees/w1"
        layout.files.add(folders: [worktree, admin])
        var plan = layout.plan(layout.request(gitDirectory: admin, workTree: worktree))
        #expect(plan?.values(prefix: "RW").filter { $0 != layout.areaPath } == [layout.project])

        // A worktree base outside the project, itself a policy root: two roots.
        layout = ConfinementLayout()
        let base = "/Users/u/Worktrees"
        layout.files.add(folders: [base + "/w2", admin])
        plan = layout.plan(layout.request(roots: [layout.project, base], gitDirectory: admin, workTree: base + "/w2"))
        #expect(plan?.values(prefix: "RW").filter { $0 != layout.areaPath } == [layout.project, base])

        // A bare repository inside a root (no work tree).
        layout = ConfinementLayout()
        plan = layout.plan(layout.request(workTree: nil))
        #expect(plan?.values(prefix: "RW").filter { $0 != layout.areaPath } == [layout.project])

        // Nested policy roots: the outermost is kept.
        layout = ConfinementLayout()
        plan = layout.plan(layout.request(roots: [layout.project + "/.git", layout.project, layout.project]))
        #expect(plan?.values(prefix: "RW").filter { $0 != layout.areaPath } == [layout.project])

        // A work tree inside no root (the git directory inside one): its own writable root. (A linked work tree: its
        // `.git` is the pointer file, which the fix round's shape rule requires.)
        layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u/Elsewhere"])
        layout.files.add(file: "/Users/u/Elsewhere/.git")
        plan = layout.plan(layout.request(workTree: "/Users/u/Elsewhere"))
        #expect(plan?.values(prefix: "RW").filter { $0 != layout.areaPath } == [layout.project, "/Users/u/Elsewhere"])
    }

    /// Fix round 1 (R1-H2): a location folder inside no policy root is granted WRITE as it is, so it must have the shape
    /// the host's resolver produces and must not reach beyond the repository. The reviewer's three probes, the honest
    /// layouts, and one row per rule. `git`/`common`/`tree` nil mean the layout's own (inside P).
    struct OutsideRow: CustomStringConvertible, Sendable {
        let name: String
        var roots: [String]? = nil
        var git: String? = nil
        var common: String? = nil
        var tree: String? = nil
        var folders: [String] = []
        var files: [String] = []
        /// The writable roots (without the area) when confined; nil when refused `.locationOutsideRoots`.
        let writable: [String]?
        var description: String { name }
    }

    static let elsewhere = "/Users/u/Elsewhere"
    static let shared = "/Users/u/code/Q/.git"
    static let outsideRows: [OutsideRow] = [
        // The reviewer's probes (each refused; each was CONFINED on the reviewed snapshot).
        OutsideRow(name: "probe 1: the work tree is the home (even a home that is a repository)", tree: "/Users/u",
                   files: ["/Users/u/.git"], writable: nil),
        OutsideRow(name: "probe 2: the git directory is the data root", git: "/Users/u/Data", writable: nil),
        OutsideRow(name: "probe 2b: the common directory is the data root, shaped as a git directory",
                   git: "/Users/u/Data", common: "/Users/u/Data", tree: "/Users/u/P",
                   folders: ["/Users/u/Data/objects", "/Users/u/Data/refs"], files: ["/Users/u/Data/HEAD"], writable: nil),
        OutsideRow(name: "probe 3: the work tree is a folder above the home", tree: "/Users", files: ["/Users/.git"],
                   writable: nil),
        // The honest layouts.
        OutsideRow(name: "a linked work tree the user made outside every root", tree: elsewhere,
                   folders: [elsewhere], files: [elsewhere + "/.git"], writable: ["/Users/u/P", elsewhere]),
        OutsideRow(name: "a chat work tree in a root of a recorded repository outside every root",
                   roots: ["/Users/u/P", "/Users/u/WT"], git: shared + "/worktrees/w1", common: shared,
                   tree: "/Users/u/WT/w1", folders: [shared + "/worktrees/w1", shared + "/objects", shared + "/refs",
                                                     "/Users/u/WT/w1"],
                   files: [shared + "/HEAD", "/Users/u/WT/w1/.git"], writable: [shared, "/Users/u/WT"]),
        // One row per rule.
        OutsideRow(name: "shape: a work tree without .git", tree: elsewhere, folders: [elsewhere], writable: nil),
        OutsideRow(name: "shape: a common directory that is no git directory", roots: ["/Users/u/P", "/Users/u/WT"],
                   git: "/Users/u/Library", common: "/Users/u/Library", tree: "/Users/u/WT/w1",
                   folders: ["/Users/u/Library", "/Users/u/WT/w1"], files: ["/Users/u/WT/w1/.git"], writable: nil),
        OutsideRow(name: "shape: a git directory that is neither the common directory nor <C>/worktrees/<n>",
                   git: "/Users/u/Library/LaunchAgents", folders: ["/Users/u/Library/LaunchAgents"], writable: nil),
        OutsideRow(name: "bound: a work tree that holds a policy root", roots: ["/Users/u/P", "/Users/u/Box/R"],
                   tree: "/Users/u/Box", folders: ["/Users/u/Box/R"], files: ["/Users/u/Box/.git"], writable: nil),
        OutsideRow(name: "bound: a work tree inside the data root", tree: "/Users/u/Data/host-git/profiles",
                   files: ["/Users/u/Data/host-git/profiles/.git"], writable: nil),
        OutsideRow(name: "bound: a work tree that is a volume", tree: "/Volumes/Ext", folders: ["/Volumes/Ext"],
                   files: ["/Volumes/Ext/.git"], writable: nil),
        OutsideRow(name: "bound: a work tree that holds a read-denied prefix", tree: "/private",
                   folders: ["/private/tmp"], files: ["/private/.git"], writable: nil),
        OutsideRow(name: "bound: a work tree that holds the git prefix", tree: "/Applications/Xcode.app",
                   files: ["/Applications/Xcode.app/.git"], writable: nil),
    ]

    @Test(arguments: outsideRows)
    func aLocationFolderOutsideTheRootsIsBounded(row: OutsideRow) {
        let layout = ConfinementLayout()
        layout.files.add(folders: row.folders)
        for file in row.files { layout.files.add(file: file) }
        let common = row.common ?? layout.common
        let request = layout.request(
            roots: row.roots, gitDirectory: row.git ?? "default", commonDirectory: row.common ?? "default",
            workTree: row.tree ?? "default",
            area: .some(layout.area(key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: common))))
        let decision = layout.decide(request)
        if let writable = row.writable {
            guard case .confined(let plan) = decision else {
                Issue.record("\(row.name): \(decision)")
                return
            }
            #expect(plan.values(prefix: "RW").filter { $0 != layout.areaPath } == writable, "\(row.name)")
        } else {
            #expect(decision == .unavailable(.locationOutsideRoots), "\(row.name)")
        }
    }

    /// R1-H2 (d): no location folder outside the roots may hold this program's own bundle (the helper lives beside it).
    @Test func aWorkTreeHoldingThisProgramIsRefused() {
        let layout = ConfinementLayout()
        guard let bundleParent = HostGitConfinementPaths.parent(Bundle.main.bundlePath), bundleParent != "/" else {
            Issue.record("no bundle folder")
            return
        }
        layout.files.add(folders: [Bundle.main.bundlePath])
        layout.files.add(file: bundleParent + "/.git")
        #expect(layout.decide(layout.request(workTree: bundleParent)) == .unavailable(.locationOutsideRoots))
    }

    @Test func aGovernedCallWithNoFolderInsideAPolicyRootIsRefused() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(roots: ["/Users/u/Other"])) == .unavailable(.locationOutsideRoots))
        #expect(layout.decide(layout.request(roots: [])) == .unavailable(.locationOutsideRoots))
        #expect(layout.decide(layout.request(gitDirectory: nil, commonDirectory: nil, workTree: nil))
            == .unavailable(.locationOutsideRoots))
    }

    /// A project the user keeps behind a link: the host hands over its root RESOLVED (its trust snapshot walks links
    /// above every root and lists `realpath` forms), and a location spelled through the link resolves into it.
    /// (Changed in fix round 1, R1-H1 (ii): a root that is ITSELF a link is no longer followed; see the next test.)
    @Test func aRootSpelledThroughALinkIsResolved() {
        let layout = ConfinementLayout()
        layout.files.links["/Users/u/link-to-P"] = layout.project
        let plan = layout.plan(
            layout.request(roots: [layout.project], gitDirectory: "/Users/u/link-to-P/.git",
                           commonDirectory: "/Users/u/link-to-P/.git", workTree: "/Users/u/link-to-P"))
        #expect(plan?.value("RW0") == layout.project)
        // A root handed over in a spelling that holds a link (the host never does: it resolves links above every root
        // itself) does not resolve to itself: dropped, so the call has no root and is refused (fail closed).
        let above = ConfinementLayout()
        above.files.links["/Users/u/shelf"] = "/Users/u"
        #expect(above.decide(above.request(roots: ["/Users/u/shelf/P"])) == .unavailable(.locationOutsideRoots))
        // Letter case and normal form are the same folder: a root in another spelling of itself is kept.
        let spelled = ConfinementLayout()
        spelled.files.links["/Users/u/p"] = spelled.project
        #expect(spelled.plan(spelled.request(roots: ["/Users/u/p"]))?.value("RW0") == spelled.project)
    }

    /// Fix round 1 (R1-H1 (ii)): an earlier confined call (or an agent) renames a root away and puts a link at its name,
    /// or swaps a folder between two nested roots for a link. The next `decide` must not follow it: such a root is
    /// dropped, and a call named through it is refused; the honest neighbours are unaffected.
    @Test func aRootThatBecameALinkIsDroppedNotFollowed() {
        // The root P itself is now a link to a folder of the home (here a stand-in for ~/Library/LaunchAgents).
        let swapped = ConfinementLayout()
        swapped.files.add(folders: ["/Users/u/Library/LaunchAgents/.git"])
        swapped.files.links[swapped.project] = "/Users/u/Library/LaunchAgents"
        #expect(swapped.decide(swapped.request()) == .unavailable(.unresolvedPath))
        // A second root, nested in the first, whose PARENT (inside P) was replaced by a link to the home: a work tree
        // named through it is refused; the outer root keeps working.
        let nested = ConfinementLayout()
        let base = nested.project + "/.agent/worktrees"
        nested.files.links[nested.project + "/.agent"] = "/Users/u"
        let worktree = base + "/x"
        #expect(nested.decide(nested.request(roots: [nested.project, base], workTree: worktree))
            == .unavailable(.unresolvedPath))
        #expect(nested.plan(nested.request(roots: [nested.project, base]))?.value("RW0") == nested.project)
        // The control (the snapshot's behaviour): with no link the nested root is a root.
        let control = ConfinementLayout()
        control.files.add(folders: [control.project + "/.agent/worktrees/x"])
        control.files.add(file: control.project + "/.agent/worktrees/x/.git")
        #expect(control.plan(control.request(
            roots: [control.project, control.project + "/.agent/worktrees"],
            workTree: control.project + "/.agent/worktrees/x"))?.value("RW0") == control.project)
    }

    @Test func moreThanEightRootsCannotArise() {
        // Every writable root holds one of at most three location folders, and the policy roots holding one folder
        // are its ancestors, so nested: after "outermost kept" there are at most three. The bound of eight
        // (`.tooManyRoots`) is a guard that `decide` cannot reach; this test pins the structural reason.
        let paths = (0..<12).map { "/r" + String(repeating: "/x", count: $0) }
        #expect(HostGitConfinementPlanner.outermost(paths) == ["/r"])
        let spread = ["/a", "/b", "/c", "/a/x", "/b/y"]
        #expect(HostGitConfinementPlanner.outermost(spread) == ["/a", "/b", "/c"])
    }

    // MARK: rule 7: case sensitivity

    @Test func aCaseSensitiveRootMakesTheProjectUnavailable() {
        let layout = ConfinementLayout()
        layout.files.caseAnswers[layout.project] = true
        #expect(layout.decide(layout.request()) == .unavailable(.caseSensitiveVolume))
        let other = ConfinementLayout()
        other.files.caseAnswers[other.hostGit + "/confine/" + other.key] = true
        #expect(other.decide(other.request()) == .unavailable(.caseSensitiveVolume))
        let profile = ConfinementLayout()
        profile.files.caseAnswers[profile.profile] = true
        #expect(profile.decide(profile.request()) == .unavailable(.caseSensitiveVolume))
    }

    @Test func anUnknownCaseAnswerIsUnavailable() {
        let layout = ConfinementLayout()
        layout.files.caseAnswers[layout.project] = .some(nil)
        #expect(layout.decide(layout.request()) == .unavailable(.caseSensitivityUnknown))
    }

    // MARK: rule 8: reads

    @Test func theWorkingDirectoryIsTheWorkdirValue() {
        let layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u/Elsewhere/cwd"])
        let plan = layout.plan(layout.request(workingDirectory: "/Users/u/Elsewhere/cwd"))
        #expect(plan?.value("WORKDIR") == "/Users/u/Elsewhere/cwd")
        #expect(layout.decide(layout.request(workingDirectory: "/Users/u/Missing")) == .unavailable(.unresolvedPath))
    }

    @Test func theGitPrefixAndExecPath() {
        let layout = ConfinementLayout()
        var plan = layout.plan(layout.request())
        #expect(plan?.value("PROFILE") == layout.profile)
        #expect(plan?.value("GITPREFIX") == layout.gitPrefix)
        #expect(plan?.values(prefix: "PROG").allSatisfy { $0 == layout.areaPath } == true)
        // An exec path outside the prefix gets a program slot; inside it, none.
        layout.files.add(folders: ["/opt/git-core", layout.gitPrefix + "/libexec/git-core"])
        plan = layout.plan(layout.request(gitExecPath: "/opt/git-core"))
        #expect(plan?.value("PROG0") == "/opt/git-core")
        plan = layout.plan(layout.request(gitExecPath: layout.gitPrefix + "/libexec/git-core"))
        #expect(plan?.value("PROG0") == layout.areaPath)
        // A git at the top of the tree never makes `/` (or a folder holding a read-denied prefix) the prefix.
        layout.files.add(file: "/bin/git")
        #expect(layout.plan(layout.request(gitExecutable: "/bin/git"))?.value("GITPREFIX") == "/bin")
        layout.files.add(file: "/git")
        #expect(layout.decide(layout.request(gitExecutable: "/git")) == .unavailable(.unresolvedPath))
        // Fix round 1 (R1-M3): a git under the home no longer makes the HOME its prefix: the folder holding git instead.
        layout.files.add(file: "/Users/u/bin/git")
        #expect(layout.plan(layout.request(gitExecutable: "/Users/u/bin/git"))?.value("GITPREFIX") == "/Users/u/bin")
    }

    /// Fix round 1 (R1-M3): a read subpath (the git prefix, the exec path, a program folder, a signing folder) that is or
    /// holds a home, a volume, a read-denied prefix, the data root or a policy root's parent refuses the call; the same
    /// kinds of folder one level deeper are slots as before.
    @Test func aReadSubpathNeverWidensToAHomeTheDataRootOrAProjectsNeighbours() {
        let layout = ConfinementLayout()
        layout.files.add(folders: [
            "/Users/u/tools/bin", "/Users/u/.ssh", "/Volumes/Ext", "/Volumes/Ext/bin", "/private", "/private/var",
            "/opt/src/Q", "/opt/src/Q/tools",
        ])
        // A git right inside a home: the prefix is its own folder; a git in a volume's top folder: refused.
        layout.files.add(file: "/Users/u/git")
        #expect(layout.decide(layout.request(gitExecutable: "/Users/u/git")) == .unavailable(.unresolvedPath))
        layout.files.add(file: "/Volumes/Ext/git")
        #expect(layout.decide(layout.request(gitExecutable: "/Volumes/Ext/git")) == .unavailable(.unresolvedPath))
        // The exec path.
        for bad in ["/Users/u", "/Volumes/Ext", "/private", "/Users/u/Data", "/opt/src"] {
            let roots = [layout.project, "/opt/src/Q"]
            #expect(layout.decide(layout.request(roots: roots, gitExecPath: bad)) == .unavailable(.unresolvedPath), "\(bad)")
        }
        #expect(layout.plan(layout.request(gitExecPath: "/Users/u/tools/bin"))?.value("PROG0") == "/Users/u/tools/bin")
        // Program folders (only those under a denied prefix get a slot, so only those can widen).
        for bad in ["/Users/u", "/Volumes/Ext", "/Users/u/Data"] {
            #expect(layout.decide(layout.request(programFolders: [bad])) == .unavailable(.unresolvedPath), "\(bad)")
        }
        #expect(layout.plan(layout.request(programFolders: ["/Volumes/Ext/bin"]))?.value("PROG0") == "/Volumes/Ext/bin")
        // Signing folders: the home is refused, `~/.ssh` is a slot.
        #expect(layout.decide(layout.request(kind: .signing, signingReads: ["/Users/u"])) == .unavailable(.unresolvedPath))
        #expect(layout.plan(layout.request(kind: .signing, signingReads: ["/Users/u/.ssh"]))?.value("SIGNR0")
            == "/Users/u/.ssh")
        // A folder inside a project (a policy root) is not its parent: fine.
        #expect(layout.plan(layout.request(roots: [layout.project, "/opt/src/Q"], gitExecPath: "/opt/src/Q/tools"))
            != nil)
    }

    @Test func programFoldersUnderADeniedPrefixGetSlots() {
        let layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u/tools/bin", "/opt/homebrew/bin"])
        let plan = layout.plan(layout.request(programFolders: ["/Users/u/tools/bin", "/opt/homebrew/bin", "/Users/u/tools/bin"]))
        #expect(plan?.values(prefix: "PROG").filter { $0 != layout.areaPath } == ["/Users/u/tools/bin"])
        let many = (0..<9).map { "/Users/u/tools/p\($0)" }
        layout.files.add(folders: many)
        #expect(layout.decide(layout.request(programFolders: many)) == .unavailable(.tooManyPaths))
    }

    @Test func readFilesAreLiteralsOutsideEveryRoot() {
        let layout = ConfinementLayout()
        layout.files.add(file: "/Users/u/.config/git/ignore")
        // A missing file in an existing folder is still a literal (git reads it if it appears).
        let plan = layout.plan(layout.request(readFiles: [
            "/Users/u/.config/git/ignore", "/Users/u/.config/git/attributes", "/Users/u/NoSuchFolder/x",
            layout.project + "/excludes",
        ]))
        #expect(plan?.values(prefix: "READ").filter { $0 != layout.areaPath }
            == ["/Users/u/.config/git/ignore", "/Users/u/.config/git/attributes"])
    }

    @Test func aUserFileInsideARootIsNeverAReadFile() {
        let layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u/Q"])
        layout.files.add(file: "/Users/u/Q/ignore")
        let plan = layout.plan(layout.request(roots: [layout.project, "/Users/u/Q"], readFiles: ["/Users/u/Q/ignore"]))
        #expect(plan?.values(prefix: "READ").allSatisfy { $0 == layout.areaPath } == true)
    }

    @Test func moreThanEightReadFilesIsUnavailable() {
        let layout = ConfinementLayout()
        let files = (0..<9).map { "/Users/u/f\($0)" }
        for file in files { layout.files.add(file: file) }
        #expect(layout.decide(layout.request(readFiles: files)) == .unavailable(.tooManyPaths))
        #expect(layout.plan(layout.request(readFiles: Array(files.prefix(8)))) != nil)
    }

    @Test func argumentFiles() {
        let layout = ConfinementLayout()
        let inArguments = layout.freshPath + "/args/pathspec-1"
        layout.files.add(file: inArguments)
        layout.files.add(file: "/Users/u/Elsewhere/message")
        // In the arguments folder: a read literal for an L call (the fresh folder is not its scratch) ...
        var plan = layout.plan(layout.request(argumentFiles: [inArguments]))
        #expect(plan?.value("READ0") == inArguments)
        // ... and no slot for a G call (its scratch is the fresh folder).
        plan = layout.plan(layout.request(kind: .signing, argumentFiles: [inArguments]))
        #expect(plan?.value("READ0") == layout.areaPath)
        // Elsewhere: a read literal; inside a root: no slot.
        layout.files.add(file: layout.project + "/patch")
        plan = layout.plan(layout.request(argumentFiles: ["/Users/u/Elsewhere/message", layout.project + "/patch"]))
        #expect(plan?.values(prefix: "READ").filter { $0 != layout.areaPath } == ["/Users/u/Elsewhere/message"])
        // Unplaceable: missing, relative, a link, a folder.
        layout.files.links["/Users/u/Elsewhere/link"] = "/Users/u/Elsewhere/message"
        layout.files.add(folders: ["/Users/u/Elsewhere/folder"])
        for bad in ["/Users/u/Elsewhere/missing", "relative/file", "/Users/u/Elsewhere/link", "/Users/u/Elsewhere/folder"] {
            #expect(layout.decide(layout.request(argumentFiles: [bad])) == .unavailable(.argumentFileOutside), "\(bad)")
        }
    }

    @Test func signingReadsOnlyForTheSigningClass() {
        let layout = ConfinementLayout()
        layout.files.add(folders: ["/Users/u/.ssh", "/private/var/folders/xy/T/signing-1"])
        let reads = ["/Users/u/.ssh", "/private/var/folders/xy/T/signing-1"]
        #expect(layout.plan(layout.request(kind: .signing, signingReads: reads))?.values(prefix: "SIGNR").prefix(2)
            == reads[...])
        #expect(layout.plan(layout.request(kind: .local, signingReads: reads))?.values(prefix: "SIGNR")
            .allSatisfy { $0 == layout.areaPath } == true)
        let five = (0..<5).map { "/Users/u/k\($0)" }
        layout.files.add(folders: five)
        #expect(layout.decide(layout.request(kind: .signing, signingReads: five)) == .unavailable(.tooManyPaths))
    }

    // MARK: rule 9 and placements

    @Test func anIndexCopyOutsideTheDataRootIsRefused() {
        let layout = ConfinementLayout()
        let copy = layout.hostGit + "/index/copy-1"
        var plan = layout.plan(layout.request(indexCopy: copy))
        #expect(plan?.value("INDEX") == copy)
        #expect(plan?.value("INDEXLOCK") == copy + ".lock")
        // An index inside the location needs no literal.
        layout.files.add(file: layout.common + "/index")
        plan = layout.plan(layout.request(indexCopy: layout.common + "/index"))
        #expect(plan?.value("INDEX") == layout.areaPath)
        // Anywhere else, or a link, or deeper than directly inside `index/`: misplaced.
        layout.files.add(folders: ["/Users/u/Elsewhere", layout.hostGit + "/index/sub"])
        layout.files.links[layout.hostGit + "/index/link"] = "/Users/u/Elsewhere/x"
        for bad in ["/Users/u/Elsewhere/index", layout.hostGit + "/index/link", layout.hostGit + "/index/sub/x",
                    layout.hostGit + "/other-index"]
        {
            #expect(layout.decide(layout.request(indexCopy: bad)) == .unavailable(.writeTargetMisplaced), "\(bad)")
        }
    }

    @Test func stagesAndSettingsCopiesArePlaced() {
        let layout = ConfinementLayout()
        let stage = layout.hostGit + "/staging/call1"
        // Fix round 1 (R1-L1): the area of an init or clone is the one leased for its stage.
        let stageArea = layout.area(key: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: stage))
        #expect(layout.plan(layout.request(kind: .clone, stage: stage, area: .some(stageArea)))?.value("STAGE") == stage)
        #expect(layout.decide(layout.request(kind: .clone)) == .unavailable(.writeTargetMisplaced))
        #expect(layout.decide(layout.request(kind: .initialise, stage: layout.hostGit + "/staging"))
            == .unavailable(.writeTargetMisplaced))
        #expect(layout.decide(layout.request(kind: .clone, stage: layout.project + "/x"))
            == .unavailable(.writeTargetMisplaced))
        let copy = layout.hostGit + "/settings-1"
        let plan = layout.plan(layout.request(kind: .configCopy(operand: copy)))
        #expect(plan?.value("COPY") == copy)
        #expect(plan?.value("COPYLOCK") == copy + ".lock")
        #expect(plan?.value("READ0") == copy)
        for bad in ["/Users/u/Elsewhere/settings", layout.hostGit + "/confine/x", "relative"] {
            #expect(layout.decide(layout.request(kind: .configCopy(operand: bad))) == .unavailable(.writeTargetMisplaced))
        }
    }

    @Test func knownHostsFilesAreRefusedInThisRound() {
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(kind: .network, knownHostsFiles: ["/Users/u/.ssh/known_hosts"]))
            == .unavailable(.writeTargetMisplaced))
    }

    // MARK: the values

    @Test func everyTokenIsPresentAbsoluteAndNonEmpty() {
        let layout = ConfinementLayout()
        guard let plan = layout.plan(layout.request()) else {
            Issue.record("not confined")
            return
        }
        #expect(HostGitConfinementKey.all.count == 43)
        #expect(Set(HostGitConfinementKey.all).count == 43)
        #expect(plan.tokens.count == 43)
        for (token, key) in zip(plan.tokens, HostGitConfinementKey.all) {
            #expect(token.hasPrefix(key + "=/"))
            #expect(token.utf8.count > key.utf8.count + 1)
        }
        // Unused slots are the area, never empty.
        #expect(plan.value("SIGNW0") == layout.areaPath)
        #expect(plan.value("KNOWN3") == layout.areaPath)
        #expect(plan.value("STAGE") == layout.areaPath)
        #expect(plan.value("SCRATCH") == layout.areaPath)
    }

    /// Paths with characters a rule text would care about pass byte for byte (they are parameters, never spliced);
    /// paths that could not be a parameter are refused.
    @Test(arguments: [
        ("/Users/u/P (copy)", true), ("/Users/u/P\"quote", true), ("/Users/u/P;semi", true),
        ("/Users/u/P=eq", true), ("/Users/u/P'single", true), ("/Users/u/P space", true),
        ("/Users/u/Caf\u{E9}", true), ("/Users/u/P\nnewline", false), ("/Users/u/P\u{0}nul", false),
        ("relative/P", false), ("", false), ("/" + String(repeating: "a", count: 1024), false),
    ])
    func aProjectPathIsPassedByteForByteOrRefused(path: String, accepted: Bool) {
        let layout = ConfinementLayout()
        layout.files.add(folders: [path + "/.git"])
        let request = layout.request(
            roots: [path], gitDirectory: path + "/.git", commonDirectory: path + "/.git", workTree: path,
            workingDirectory: path,
            area: .some(HostGitConfinementArea(
                path: layout.hostGit + "/confine/k/L-0", freshPath: layout.hostGit + "/confine/k/L-f1",
                hostGitFolder: layout.hostGit,
                repositoryKey: HostGitConfinementPool.repositoryKey(resolvedCommonDirectory: path + "/.git"),
                pool: nil, lease: nil)))
        let decision = layout.decide(request)
        if accepted {
            guard case .confined(let plan) = decision else {
                Issue.record("refused: \(decision)")
                return
            }
            #expect(Array(plan.value("RW0").utf8) == Array(path.utf8))
            #expect(Array(plan.value("WORKDIR").utf8) == Array(path.utf8))
            #expect(plan.tokens[0].utf8.elementsEqual(("RW0=" + path).utf8))
        } else {
            #expect(decision == .unavailable(.unresolvedPath))
        }
    }

    @Test func aValueOfExactly1024BytesIsAccepted() {
        #expect(HostGitConfinementPaths.isValidValue("/" + String(repeating: "a", count: 1023)))
        #expect(!HostGitConfinementPaths.isValidValue("/" + String(repeating: "a", count: 1024)))
    }

    /// The helper accepts only normalised values; every final value is checked so (a refusal, never a helper failure).
    @Test func finalValuesAreNormalised() {
        for good in ["/a", "/a/b", "/a/.b", "/a/b..c"] { #expect(HostGitConfinementPaths.isNormalisedValue(good), "\(good)") }
        for bad in ["/", "//a", "/a/", "/a//b", "/a/./b", "/a/..", "/a/../b", "/.", "a/b"] {
            #expect(!HostGitConfinementPaths.isNormalisedValue(bad), "\(bad)")
        }
        // A policy root `/` holds the data folder: refused before any value is made.
        let layout = ConfinementLayout()
        #expect(layout.decide(layout.request(roots: ["/"])) == .unavailable(.scratchUnavailable))
    }

    #if !os(Windows)
    /// The live `realpath`: a resolved path whose bytes are not UTF-8 is refused (never repaired into another path).
    @Test func aResolvedPathThatIsNotUTF8IsRefused() throws {
        let base = try ConfinementTemporaryFolder()
        defer { base.remove() }
        var name: [CChar] = Array((base.path + "/").utf8CString.dropLast())
        name.append(CChar(bitPattern: 0xFF))
        name.append(0)
        if mkdir(name, 0o700) == 0 {
            let link = base.path + "/link"
            #expect(name.withUnsafeBufferPointer { symlink($0.baseAddress!, link) } == 0)
            #expect(HostGitConfinementFileFacts.live.realpath(link) == nil)
        } else {
            // APFS refuses a name that is not UTF-8 (EILSEQ): such a path cannot exist there at all. Linux makes it.
            #if os(Linux)
            Issue.record("mkdir of a non-UTF-8 name failed on Linux: \(errno)")
            #endif
        }
        #expect(HostGitConfinementFileFacts.live.realpath(base.path) == base.path)
        // A newline in a resolved name is refused too.
        let newline = base.path + "/a\nb"
        #expect(mkdir(newline, 0o700) == 0)
        #expect(HostGitConfinementFileFacts.live.realpath(newline) == nil)
    }
    #endif

    // MARK: wrap

    @Test func theWrappedCommandLineIsExact() {
        let layout = ConfinementLayout()
        guard let plan = layout.plan(layout.request()) else {
            Issue.record("not confined")
            return
        }
        let wrapped = HostGitConfinement.wrap(
            executable: layout.git, arguments: ["status", "--", "a b", "KEY=VALUE"],
            environment: ["TMPDIR": "/private/tmp", "GIT_DIR": layout.common], plan: plan, helperPath: "/App/helper")
        #expect(wrapped.executable == "/App/helper")
        #expect(wrapped.arguments == ["1", "L"] + plan.tokens + ["--", layout.git, "status", "--", "a b", "KEY=VALUE"])
        // The helper's prefix: version, class, 43 tokens, "--", the executable (47), then the 4 git arguments.
        #expect(wrapped.arguments.count == 47 + 4)
        #expect(wrapped.environment == ["TMPDIR": layout.areaPath + "/tmp", "GIT_DIR": layout.common])
        #expect(HostGitConfinement.unwrapped(wrapped.arguments) == ["status", "--", "a b", "KEY=VALUE"])
        #expect(HostGitConfinement.unwrapped(["status"]) == nil)
    }

    /// Fix round 1 (R1-L2, note N3): the class letter announces a compiled profile (`L+`) exactly when one was handed out
    /// for the plan (every copy of it sees that); the announcement changes neither the plan's equality nor the token count;
    /// no `DYLD_*` variable reaches the helper.
    @Test func theWrappedCommandLineAnnouncesAHandedOutProfileAndDropsDYLD() {
        let layout = ConfinementLayout()
        guard let plan = layout.plan(layout.request()), let twin = layout.plan(layout.request()) else {
            Issue.record("not confined")
            return
        }
        let environment = ["DYLD_INSERT_LIBRARIES": "/x/evil.dylib", "DYLD_LIBRARY_PATH": "/x", "PATH": "/usr/bin"]
        let before = HostGitConfinement.wrap(
            executable: layout.git, arguments: ["status"], environment: environment, plan: plan, helperPath: "/h")
        #expect(before.arguments[1] == "L")
        #expect(before.environment == ["PATH": "/usr/bin", "TMPDIR": layout.areaPath + "/tmp"])
        let copy = plan
        copy.delivery.markDelivered()
        let after = HostGitConfinement.wrap(
            executable: layout.git, arguments: ["status"], environment: environment, plan: plan, helperPath: "/h")
        #expect(after.arguments[1] == "L+")
        #expect(after.arguments.count == before.arguments.count)
        #expect(Array(after.arguments[2...]) == Array(before.arguments[2...]))
        #expect(HostGitConfinement.unwrapped(after.arguments) == ["status"])
        // Another plan of the same call is not announced, and is still equal (the delivery is no part of `==`).
        #expect(twin == plan)
        #expect(HostGitConfinement.wrap(
            executable: layout.git, arguments: [], environment: [:], plan: twin, helperPath: "/h").arguments[1] == "L")
    }

    @Test func aSigningCallsScratchIsTheFreshFolder() {
        let layout = ConfinementLayout()
        guard let local = layout.plan(layout.request()), let signing = layout.plan(layout.request(kind: .signing)) else {
            Issue.record("not confined")
            return
        }
        #expect(signing.value("SCRATCH") == layout.freshPath)
        let wrapped = HostGitConfinement.wrap(
            executable: layout.git, arguments: ["commit"], environment: [:], plan: signing, helperPath: "/h")
        #expect(wrapped.environment["TMPDIR"] == layout.freshPath + "/tmp")
        // No value an earlier (local) plan made writable covers the fresh folder.
        let writableKeys = HostGitConfinementKey.writableRoots + ["SCRATCH", "INDEX", "INDEXLOCK", "COPY", "COPYLOCK",
                                                                  "STAGE"] + HostGitConfinementKey.knownHosts
                                                                  + HostGitConfinementKey.signingWrites
        for key in writableKeys {
            #expect(!HostGitConfinementPaths.isInside(layout.freshPath, root: local.value(key)), "\(key)")
        }
        #expect(local.isCacheable)
        #expect(!signing.isCacheable)
    }

    // MARK: the cache key

    @Test func twoPlansThatDifferInOneValueHaveDifferentCacheKeys() {
        let layout = ConfinementLayout()
        guard let base = layout.plan(layout.request()) else {
            Issue.record("not confined")
            return
        }
        for index in 0..<43 {
            var values = base.values
            values[index] += "x"
            let changed = HostGitConfinementPlan(
                profileClass: base.profileClass, values: values, locationSpellings: [], markerDirectory: nil,
                profileSpellings: [])
            #expect(changed.cacheKey != base.cacheKey, "\(HostGitConfinementKey.all[index])")
        }
        let otherClass = HostGitConfinementPlan(
            profileClass: .network, values: base.values, locationSpellings: [], markerDirectory: nil,
            profileSpellings: [])
        #expect(otherClass.cacheKey != base.cacheKey)
        // Precomposed and decomposed spellings are different plans and different keys (bytes, not String equality).
        let precomposed = base.values.enumerated().map { $0.offset == 0 ? "/Users/u/Caf\u{E9}" : $0.element }
        let decomposed = base.values.enumerated().map { $0.offset == 0 ? "/Users/u/Cafe\u{301}" : $0.element }
        let first = HostGitConfinementPlan(
            profileClass: .local, values: precomposed, locationSpellings: [], markerDirectory: nil, profileSpellings: [])
        let second = HostGitConfinementPlan(
            profileClass: .local, values: decomposed, locationSpellings: [], markerDirectory: nil, profileSpellings: [])
        #expect(first != second)
        #expect(first.cacheKey != second.cacheKey)
    }

    // MARK: links

    /// The owner's stated limit (F0-11, limit 193): a hard link made BEFORE the call, inside a root, to a file outside
    /// it is written through by a confined call. No rule can see it (the confinement judges the path), and `decide`
    /// does not look for it: the plan names only the root. This test documents the limit; it is not a fix.
    @Test func aHardLinkMadeBeforehandIsAStatedLimit() throws {
        let base = try ConfinementTemporaryFolder()
        defer { base.remove() }
        let project = base.path + "/P"
        let outside = base.path + "/outside"
        try FileManager.default.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
        #expect(FileManager.default.createFile(atPath: outside, contents: Data("orig".utf8)))
        #expect(link(outside, project + "/inside-name") == 0)
        var info = stat()
        #expect(lstat(project + "/inside-name", &info) == 0 && info.st_nlink == 2)
        let resolved = try #require(HostGitConfinementFileFacts.live.realpath(project))
        #expect(HostGitConfinementPaths.isInside(resolved + "/inside-name", root: resolved))
        #expect(!HostGitConfinementPaths.isInside(outside, root: resolved))
    }

    // MARK: the surface: what a client can and cannot do

    /// The compile probes of freeze (d.0), run by the compiler: a client may build a request from `roots()` and
    /// `leaseArea`, switch over the decision and call `classify` and `compiledProfile`; it can NOT make roots, an area
    /// or a plan itself, and a plain `import` sees no group C type. The control must compile (so a missing compiler or
    /// module fails this test instead of passing it).
    @Test func aClientCannotMakeRootsAnAreaOrAPlan() throws {
        let probe = try ConfinementCompilerProbe()
        defer { probe.remove() }
        let control = try probe.typecheck("""
            import Foundation
            @_spi(HostSafety) import HydrangeaHostSafety
            func use(_ state: HostGitConfinementState) async {
                let request = HostGitConfinementRequest(
                    switchOn: true, governed: true, callKind: .local, roots: state.roots(),
                    commonDirectory: "/p/.git", gitDirectory: "/p/.git", workTree: "/p", workingDirectory: "/p",
                    profileFolder: "/s", gitExecutable: "/usr/bin/git", gitExecPath: nil, programFolders: [],
                    readFiles: [], argumentFiles: [], signingReads: [], knownHostsFiles: [], indexCopy: nil,
                    stage: nil, area: state.leaseArea(repository: "/p/.git"))
                switch HostGitConfinement.decide(request, status: await state.status()) {
                case .off, .notGoverned, .unavailable: break
                case .confined(let plan):
                    _ = plan.profileClass
                    _ = await state.compiledProfile(for: plan)
                    _ = HostGitConfinement.classify(status: 0, stderr: "", statusByte: nil, plan: plan)
                }
                request.area?.release()
            }
            """)
        #expect(control.status == 0, "the control did not compile: \(control.output)")
        let roots = try probe.typecheck("""
            @_spi(HostSafety) import HydrangeaHostSafety
            let roots = HostGitConfinementRoots(policyPaths: ["/"])
            """)
        #expect(roots.status != 0 && roots.output.contains("inaccessible due to 'internal' protection level"),
                "\(roots.output)")
        let area = try probe.typecheck("""
            @_spi(HostSafety) import HydrangeaHostSafety
            let area = HostGitConfinementArea(path: "/", freshPath: "/", hostGitFolder: "/", repositoryKey: nil, pool: nil, lease: nil)
            """)
        #expect(area.status != 0 && area.output.contains("inaccessible due to 'internal' protection level"),
                "\(area.output)")
        let plan = try probe.typecheck("""
            @_spi(HostSafety) import HydrangeaHostSafety
            let plan = HostGitConfinementPlan(profileClass: .local, values: [], locationSpellings: [], markerDirectory: nil, profileSpellings: [])
            """)
        #expect(plan.status != 0 && plan.output.contains("inaccessible due to 'internal' protection level"),
                "\(plan.output)")
        let plain = try probe.typecheck("""
            import HydrangeaHostSafety
            let kind: HostGitConfinementClass = .local
            """)
        #expect(plain.status != 0 && plain.output.contains("HostGitConfinementClass"), "\(plain.output)")
    }
}

/// A temporary folder on the test's own `TMPDIR`, resolved; removed by the test.
struct ConfinementTemporaryFolder {
    let path: String

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("confine-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        guard let resolved = HostGitConfinementFileFacts.live.realpath(base.path) else {
            throw CocoaError(.fileNoSuchFile)
        }
        path = resolved
    }

    func remove() {
        // Make every folder writable again first (a test may have closed one), then remove.
        if let enumerator = FileManager.default.enumerator(atPath: path) {
            for case let relative as String in enumerator {
                chmod(path + "/" + relative, 0o700)
            }
        }
        try? FileManager.default.removeItem(atPath: path)
    }
}

/// Runs the Swift compiler of this toolchain on a small client of the built module (`-typecheck`).
struct ConfinementCompilerProbe {
    let folder: ConfinementTemporaryFolder
    let compiler: [String]
    let modules: String

    struct Result {
        let status: Int32
        let output: String
    }

    init() throws {
        folder = try ConfinementTemporaryFolder()
        guard let modules = Self.findModules() else {
            folder.remove()
            Issue.record("the built HydrangeaHostSafety module was not found beside the test bundle")
            throw CocoaError(.fileNoSuchFile)
        }
        self.modules = modules
        #if os(macOS)
        compiler = ["/usr/bin/xcrun", "swiftc"]
        #else
        guard let swiftc = Self.findOnPath("swiftc") else {
            folder.remove()
            Issue.record("swiftc was not found on PATH")
            throw CocoaError(.fileNoSuchFile)
        }
        compiler = [swiftc]
        #endif
    }

    func remove() {
        folder.remove()
    }

    func typecheck(_ source: String) throws -> Result {
        let file = folder.path + "/probe-\(UUID().uuidString).swift"
        try source.write(toFile: file, atomically: true, encoding: .utf8)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: compiler[0])
        process.arguments = Array(compiler.dropFirst()) + [
            "-typecheck", "-swift-version", "6", "-I", modules, "-module-cache-path", folder.path + "/cache", file,
        ]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Result(status: process.terminationStatus, output: String(decoding: data, as: UTF8.self))
    }

    /// The folder holding `HydrangeaHostSafety.swiftmodule`: `Modules/` beside the test bundle (SwiftPM 6), or the
    /// build folder itself.
    static func findModules() -> String? {
        var starts = CommandLine.arguments.filter { $0.hasPrefix("/") }
        starts += Bundle.allBundles.map(\.bundlePath)
        starts.append(Bundle.main.bundlePath)
        for start in starts {
            var folder = URL(fileURLWithPath: start)
            for _ in 0..<5 {
                folder.deleteLastPathComponent()
                for candidate in [folder.appendingPathComponent("Modules"), folder] {
                    let module = candidate.appendingPathComponent("HydrangeaHostSafety.swiftmodule").path
                    if FileManager.default.fileExists(atPath: module) { return candidate.path }
                }
            }
        }
        return nil
    }

    static func findOnPath(_ name: String) -> String? {
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for folder in path.split(separator: ":") {
            let candidate = String(folder) + "/" + name
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return nil
    }
}

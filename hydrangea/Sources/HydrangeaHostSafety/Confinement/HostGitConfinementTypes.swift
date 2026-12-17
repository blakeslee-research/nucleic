import Foundation
import Synchronization

// The value types of the host-git confinement (round SB1; the owner's approved member list of 2026-12-14, group C of
// `SPI-APPROVED.txt`). Every `@_spi(HostSafety) public` declaration below is one of those members, spelled as approved;
// everything else is internal (tests reach it with `@testable import`).
//
// Two of the inputs are deliberately NOT plain values: the writable roots (`HostGitConfinementRoots`) and the writable
// scratch area (`HostGitConfinementArea`). Neither has an initialiser outside this module, so a caller can hand the
// decision core only roots that came from the root source the host installed once (`HostGitConfinementState.roots()`)
// and an area that came from the pool (`HostGitConfinementState.leaseArea(repository:)`). A plan
// (`HostGitConfinementPlan`) comes only from `HostGitConfinement.decide`.

/// The six confinement classes; the raw value is the class letter the helper takes on its command line.
@_spi(HostSafety) public enum HostGitConfinementClass: String, Sendable, Equatable, CaseIterable {
    case local = "L"
    case signing = "G"
    case network = "N"
    case configCopy = "K"
    case initialise = "S"
    case clone = "C"
}

/// What the caller says the call is; the core maps it to a class.
@_spi(HostSafety) public enum HostGitConfinementCallKind: Sendable, Equatable {
    case local
    case signing
    case network
    /// A `config --file <operand>` call on a settings copy under the host's data folder (round SB2's calls).
    case configCopy(operand: String)
    case initialise
    case clone
}

/// One call, described with plain values except the roots and the area (see the file comment).
///
/// Write-granting inputs (`commonDirectory`, `gitDirectory`, `workTree`, `indexCopy`, `stage`, the operand of
/// `.configCopy`) are bounded by the core; every other path can only widen what git may READ.
@_spi(HostSafety) public struct HostGitConfinementRequest: Sendable {
    @_spi(HostSafety) public let switchOn: Bool
    @_spi(HostSafety) public let governed: Bool
    @_spi(HostSafety) public let callKind: HostGitConfinementCallKind
    @_spi(HostSafety) public let roots: HostGitConfinementRoots
    @_spi(HostSafety) public let commonDirectory: String?
    @_spi(HostSafety) public let gitDirectory: String?
    @_spi(HostSafety) public let workTree: String?
    @_spi(HostSafety) public let workingDirectory: String
    @_spi(HostSafety) public let profileFolder: String
    @_spi(HostSafety) public let gitExecutable: String
    @_spi(HostSafety) public let gitExecPath: String?
    @_spi(HostSafety) public let programFolders: [String]
    @_spi(HostSafety) public let readFiles: [String]
    @_spi(HostSafety) public let argumentFiles: [String]
    @_spi(HostSafety) public let signingReads: [String]
    @_spi(HostSafety) public let knownHostsFiles: [String]
    @_spi(HostSafety) public let indexCopy: String?
    @_spi(HostSafety) public let stage: String?
    @_spi(HostSafety) public let area: HostGitConfinementArea?

    @_spi(HostSafety) public init(
        switchOn: Bool, governed: Bool, callKind: HostGitConfinementCallKind, roots: HostGitConfinementRoots,
        commonDirectory: String?, gitDirectory: String?, workTree: String?, workingDirectory: String,
        profileFolder: String, gitExecutable: String, gitExecPath: String?, programFolders: [String],
        readFiles: [String], argumentFiles: [String], signingReads: [String], knownHostsFiles: [String],
        indexCopy: String?, stage: String?, area: HostGitConfinementArea?
    ) {
        self.switchOn = switchOn
        self.governed = governed
        self.callKind = callKind
        self.roots = roots
        self.commonDirectory = commonDirectory
        self.gitDirectory = gitDirectory
        self.workTree = workTree
        self.workingDirectory = workingDirectory
        self.profileFolder = profileFolder
        self.gitExecutable = gitExecutable
        self.gitExecPath = gitExecPath
        self.programFolders = programFolders
        self.readFiles = readFiles
        self.argumentFiles = argumentFiles
        self.signingReads = signingReads
        self.knownHostsFiles = knownHostsFiles
        self.indexCopy = indexCopy
        self.stage = stage
        self.area = area
    }
}

/// What one confined call may touch, made only by `HostGitConfinement.decide`. Only the class is visible outside the
/// module; the 43 parameter values, the location's folders (for `classify`) and the cache key are internal.
///
/// Every stored path is kept as its UTF-8 bytes, so the synthesized `==` compares bytes: two spellings that Swift's
/// `String` equality would merge (precomposed and decomposed) are different plans, as they are different profiles.
@_spi(HostSafety) public struct HostGitConfinementPlan: Sendable, Equatable {
    @_spi(HostSafety) public let profileClass: HostGitConfinementClass
    /// The 43 values, in `HostGitConfinementKey.all` order, as bytes.
    let valueBytes: [[UInt8]]
    /// The location's folders as git may print them: the spellings the caller gave and the resolved ones (git directory,
    /// common directory, work tree, the profile folder), as bytes. Used only by `classify`.
    let locationSpellings: [[UInt8]]
    /// The resolved git directory (for the half-done markers), as bytes; nil for a call with no location.
    let markerDirectory: [UInt8]?
    /// The profile folder as given and as resolved, as bytes (`classify`'s config-lock form names `<profile>/config`).
    let profileSpellings: [[UInt8]]
    /// Whether a compiled profile was handed out for this plan (shared by every copy; never part of `==`): `wrap` then
    /// announces it to the helper (fix round 1, R1-L2).
    let delivery: HostGitConfinementPlanDelivery

    init(
        profileClass: HostGitConfinementClass, values: [String], locationSpellings: [String],
        markerDirectory: String?, profileSpellings: [String]
    ) {
        self.profileClass = profileClass
        self.valueBytes = values.map { Array($0.utf8) }
        self.locationSpellings = locationSpellings.map { Array($0.utf8) }
        self.markerDirectory = markerDirectory.map { Array($0.utf8) }
        self.profileSpellings = profileSpellings.map { Array($0.utf8) }
        self.delivery = HostGitConfinementPlanDelivery()
    }

    /// The 43 values as strings (they were made from strings, so the bytes are valid UTF-8).
    var values: [String] { valueBytes.map { String(decoding: $0, as: UTF8.self) } }

    /// The 43 `KEY=VALUE` tokens of protocol 1, in key order.
    var tokens: [String] {
        zip(HostGitConfinementKey.all, values).map { "\($0)=\($1)" }
    }

    /// The call's scratch (`SCRATCH`): the pooled area, or the lease's fresh folder for class G. `TMPDIR` is its `tmp/`.
    var scratchPath: String { String(decoding: valueBytes[HostGitConfinementKey.scratchIndex], as: UTF8.self) }

    /// Whether a compiled profile of this plan is worth keeping: a signing plan names a fresh folder used once.
    var isCacheable: Bool { profileClass != .signing }

    /// The compiled-profile cache key: the class letter and every one of the 43 values, as bytes (a compiled profile bakes
    /// in every value: F0-1 "blob wins"). Values are separated by a NUL byte, which no value can hold.
    var cacheKey: [UInt8] {
        var key = Array(profileClass.rawValue.utf8)
        for value in valueBytes {
            key.append(0)
            key.append(contentsOf: value)
        }
        return key
    }
}

/// Fix round 1 (review R1-L2): set when `HostGitConfinementState.compiledProfile(for:)` hands out a compiled profile for
/// a plan, read by `HostGitConfinement.wrap`, which then announces the profile on the helper's command line (`L+`): the
/// helper reads descriptor 4 only when told so. A reference shared by every copy of the plan; equal for any two plans
/// (it records what the host did with a plan, not what the plan is), so it changes neither `==` nor the cache key.
struct HostGitConfinementPlanDelivery: Sendable, Equatable {
    final class Flag: Sendable {
        let delivered = Atomic<Bool>(false)
    }

    let flag = Flag()

    var isDelivered: Bool { flag.delivered.load(ordering: .acquiring) }

    func markDelivered() {
        flag.delivered.store(true, ordering: .releasing)
    }

    static func == (lhs: HostGitConfinementPlanDelivery, rhs: HostGitConfinementPlanDelivery) -> Bool { true }
}

/// Why a governed call cannot be confined. A write is then refused; a read runs as without the switch.
@_spi(HostSafety) public enum HostGitConfinementUnavailable: String, Sendable, Equatable, CaseIterable {
    case helperMissing = "helper-missing"
    case helperRefused = "helper-refused"
    case selfTestFailed = "self-test-failed"
    case selfTestPending = "self-test-pending"
    case caseSensitiveVolume = "case-sensitive"
    case caseSensitivityUnknown = "case-unknown"
    case tooManyRoots = "too-many-roots"
    case tooManyPaths = "too-many-paths"
    case unresolvedPath = "unresolved-path"
    case argumentFileOutside = "argument-file"
    case scratchUnavailable = "scratch"
    case locationOutsideRoots = "location-outside-roots"
    case writeTargetMisplaced = "write-target"
}

/// The decision for one call.
@_spi(HostSafety) public enum HostGitConfinementDecision: Sendable, Equatable {
    /// The switch is off: nothing changes, byte for byte.
    case off
    /// The call is outside the host's predicate: it runs as without the switch.
    case notGoverned
    case confined(HostGitConfinementPlan)
    case unavailable(HostGitConfinementUnavailable)
}

/// What a confined call's exit, stderr and status byte say.
@_spi(HostSafety) public enum HostGitConfinedOutcome: Sendable, Equatable {
    /// Nothing the confinement did is visible (an ordinary git failure is `.clean` too).
    case clean
    case acceptedLoss(HostGitAcceptedLoss)
    /// A write git believed inside the location was refused (a link redirected it): the host quarantines the repository.
    case refusedInsideLocation(halfDone: HostGitHalfDoneState)
    /// A write outside the location was refused, and the call failed.
    case refusedElsewhere
    /// The helper's status byte: the helper itself failed (usage, parameter, apply, exec).
    case helperFailed(UInt8)
}

/// The refusals the design accepts: the call goes on, a side effect outside the location is lost.
@_spi(HostSafety) public enum HostGitAcceptedLoss: String, Sendable, Equatable, CaseIterable {
    case branchConfigLock = "branch-config-lock"
    case alternateOutside = "alternate-outside"
    case localRemoteOutside = "local-remote-outside"
    case credentialStoreOutside = "credential-store-outside"
}

/// The operation state git left in the git directory after a refused call (`lstat`, no link followed). Empty markers
/// mean git left none; after a refused rebase, switch or fast-forward merge the index and work tree can still sit at the
/// target with no marker at all (F0-3).
@_spi(HostSafety) public struct HostGitHalfDoneState: Sendable, Equatable {
    @_spi(HostSafety) public let markers: [Marker]

    @_spi(HostSafety) public enum Marker: String, Sendable, Equatable, CaseIterable {
        case mergeHead = "MERGE_HEAD"
        case cherryPickHead = "CHERRY_PICK_HEAD"
        case revertHead = "REVERT_HEAD"
        case rebaseMerge = "rebase-merge"
        case rebaseApply = "rebase-apply"
        case sequencer = "sequencer"
    }

    init(markers: [Marker]) {
        self.markers = markers
    }
}

/// The state of the confinement in this process.
@_spi(HostSafety) public enum HostGitConfinementStatus: Sendable, Equatable {
    case pending
    case available
    case unavailable(HostGitConfinementUnavailable)
}

/// The policy's agent-writable roots, as the root source the host installed returned them (spelled as given; `decide`
/// resolves them). No initialiser outside this module: roots come only from `HostGitConfinementState.roots()`.
@_spi(HostSafety) public struct HostGitConfinementRoots: Sendable, Equatable {
    let paths: [String]

    init(policyPaths: [String]) {
        self.paths = policyPaths
    }
}

/// A scratch area leased from the pool for one call. Writable for the confined git, so never a plain string: only the
/// pool makes one. Released exactly once (`release()` is idempotent).
///
/// Two folders under `<data root>/host-git/confine/<repository key>/`:
/// - the pooled area `<launch>-<n>/` (with `tmp/`): reused by later calls of the same repository, so its compiled
///   profiles are reused; the `TMPDIR` and the scratch of every class but G;
/// - a FRESH folder `<launch>-f<k>/` (with `tmp/` and `args/`), made for this lease alone and removed by `release()`:
///   a name no earlier rule set of this launch could write. It holds the argument files (`argumentsFolder`) of every
///   call, and is the scratch and `TMPDIR` of a signing (G) call: a process left over from an earlier call of the
///   repository, which may still write the pooled area, can neither replace a file the host wrote for git nor the
///   buffer git hands the signer.
@_spi(HostSafety) public final class HostGitConfinementArea: Sendable {
    /// The pooled area folder, resolved (no link in it), as the pool made it.
    let path: String
    /// This lease's fresh folder, resolved.
    let freshPath: String
    /// `<resolved data root>/host-git`: where index copies, stages and settings copies must lie.
    let hostGitFolder: String
    /// The repository key the area was leased for (nil: the self-test's folder, which serves no repository).
    let repositoryKey: String?
    /// The pool that leased it (nil for a test area that no pool owns).
    let pool: HostGitConfinementPool?
    /// The pool's bookkeeping for this lease.
    let lease: HostGitConfinementPool.Lease?
    let released = Atomic<Bool>(false)

    init(
        path: String, freshPath: String, hostGitFolder: String, repositoryKey: String?, pool: HostGitConfinementPool?,
        lease: HostGitConfinementPool.Lease?
    ) {
        self.path = path
        self.freshPath = freshPath
        self.hostGitFolder = hostGitFolder
        self.repositoryKey = repositoryKey
        self.pool = pool
        self.lease = lease
    }

    /// Where the host writes a file it names for git: `<fresh>/args`, empty and never writable by an earlier call's
    /// rules. Write each file with an exclusive create (`O_CREAT | O_EXCL | O_NOFOLLOW`).
    @_spi(HostSafety) public var argumentsFolder: String { freshPath + "/args" }

    /// Returns the area to the pool: the fresh folder removed, the pooled area emptied by descriptor (no link followed)
    /// for the next call, or retired when it cannot be emptied (a one-off area is removed). Idempotent; call it after
    /// the call's after-call steps.
    @_spi(HostSafety) public func release() {
        guard released.compareExchange(expected: false, desired: true, ordering: .acquiringAndReleasing).exchanged
        else { return }
        if let pool, let lease { pool.finish(lease) }
    }

    deinit {
        // A leased area that is dropped without `release()` still goes back (or is retired): never leaked as "busy".
        if !released.load(ordering: .acquiring), let pool, let lease {
            pool.finish(lease)
        }
    }
}

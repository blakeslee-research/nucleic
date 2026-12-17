import Foundation
import HydrangeaCore
@_spi(HostSafety) import HydrangeaHostSafety
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
// os.Logger on Darwin; the stderr shim (HydrangeaCore's PortableLogging) elsewhere.
#if canImport(os)
import os
#endif

/// What the user sees (section 3.10) and the repository hash of the log lines (section 3.13).
enum HostGitNotices {
    static let dedupeInterval: TimeInterval = 600

    /// Installs the one sink notices are delivered to.
    static func install(_ sink: @escaping @Sendable (HostGitNotice) -> Void) {
        hostGitNoticeState.lock.withLock { hostGitNoticeState.sink = sink }
    }

    /// Installs the sink that also learns WHO started the call that raised the notice (`HostGitCallOrigin`, read where
    /// the notice is posted). When it is installed it is the one called; `install(_:)` stays for a caller that does not
    /// care (it is then called as before, for every origin). The app's store installs this one.
    static func install(originSink: @escaping @Sendable (HostGitNotice, HostGitCallOrigin) -> Void) {
        hostGitNoticeState.lock.withLock { hostGitNoticeState.originSink = originSink }
    }

    /// Dedupes by `noticeKey` (per repository, kind, detail, the verb where it selects the text, and key set; once per
    /// repository or per run for the kinds `repetition` says), then calls the sink.
    ///
    /// The origin of the call is read here, in the posting task. A notice raised by a BACKGROUND call (a timer, a launch
    /// pass) is de-duplicated apart from the same notice raised by a call the user started: the background one must never
    /// use up the ten minutes of the other (a refusal at launch would otherwise hide the same refusal when the user then
    /// acts). The once-only kinds keep one key whatever the origin.
    static func post(_ notice: HostGitNotice) {
        let origin = HostGitCallOrigin.current
        let once = notice.kind.repetition != .everyInterval
        let key = noticeKey(notice) + (origin == .background && !once ? "\u{1F}background" : "")
        #if DEBUG
        if let capture = testCapture {
            capture.record(notice: notice, key: key, once: once, origin: origin)
            return
        }
        #endif
        let now = Date()
        // The sink is called outside the lock: it may post again, or take its own time.
        let delivery: (@Sendable (HostGitNotice, HostGitCallOrigin) -> Void)? = hostGitNoticeState.lock.withLock {
            let admitted = once
                ? HostGitDedupe.admit(key: key, now: now, in: &hostGitNoticeState.onceTimes, interval: .infinity)
                : HostGitDedupe.admit(key: key, now: now, in: &hostGitNoticeState.noticeTimes)
            guard admitted else { return nil }
            if let originSink = hostGitNoticeState.originSink { return originSink }
            guard let sink = hostGitNoticeState.sink else { return nil }
            return { notice, _ in sink(notice) }
        }
        delivery?(notice, origin)
    }

    /// Writes one host-git log line (section 3.13). A line with the same `dedupeKey` is written at most once
    /// per `dedupeInterval`; `nil` writes every time. Never throws, never blocks on a sink.
    static func log(_ line: String, dedupeKey: String?) {
        let level = HostGitLogLevel.of(line)
        #if DEBUG
        if let capture = testCapture {
            capture.record(line: line, level: level, dedupeKey: dedupeKey)
            return
        }
        #endif
        if let dedupeKey {
            let now = Date()
            let admitted = hostGitNoticeState.lock.withLock {
                HostGitDedupe.admit(key: dedupeKey, now: now, in: &hostGitNoticeState.logTimes)
            }
            guard admitted else { return }
        }
        switch level {
        case .info: hostGitLogger.info("\(line, privacy: .public)")
        case .notice: hostGitLogger.notice("\(line, privacy: .public)")
        case .error: hostGitLogger.error("\(line, privacy: .public)")
        case .fault: hostGitLogger.fault("\(line, privacy: .public)")
        }
    }

    /// A config key as notices and log lines may show it (section 3.10).
    static func redact(key: String) -> String {
        // `section.subsection.name`: the subsection is everything between the first and the last dot.
        guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: "."), first < last else { return key }
        let section = key[key.startIndex..<first]
        let subsection = key[key.index(after: first)..<last]
        let name = key[key.index(after: last)...]
        let redactedSections: Set<String> = ["credential", "url", "http", "lfs", "remote", "includeif"]
        let hides = redactedSections.contains(section.lowercased())
            || subsection.contains("://") || subsection.contains("@") || subsection.contains("/")
            // Not in 3.10's list: a subsection with a space or a control character could forge a log field.
            || subsection.unicodeScalars.contains { $0.value < 0x21 || $0.value == 0x7F }
        guard hides else { return key }
        return "\(section).….\(name)"
    }

    /// First 8 hex digits of SHA-256 of the canonical common directory (log lines, section 3.13).
    static func repositoryHash(commonDirectory: String) -> String {
        let digest = SHA256.hash(data: Data(commonDirectory.utf8))
        return digest.prefix(4).map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }

    /// The de-duplication key of a notice (section 3.10; round 6d, delta review 9 S5-2).
    ///
    /// - `everyInterval` kinds: repository, kind, detail, the verb's text group (`Kind.textVerb`) and key set, so a cause
    ///   never hides another for ten minutes (an `init` refusal and a later link refusal of the same folder, two different
    ///   location causes, two profile failures), while verbs that read the same text (`status`, `diff`, `log` of one
    ///   refused repository) still collapse into one banner. A detail that is not 1 to 40 plain characters counts as `?`,
    ///   so no value can multiply the keys.
    /// - `oncePerRepository` kinds: repository, kind and detail (hooks, signing): one banner per repository, cause and
    ///   app run. Round 6e (review A1, S3-5): the detail is part of the key, so a `signingSkipped` `global-key` no longer
    ///   hides a later `unsigned` (nor `hooksSkipped` `global` a later `repository`). Still no flood: the posters pass only
    ///   fixed codes (signing: `unsigned`, `no-key`, `no-program`, `global-key`; hooks: `repository`, `global`), and any
    ///   other detail counts as `-` or `?` (`keyPart`), so a repository has at most ten such keys (the six codes, plus
    ///   `-` and `?` for each kind); the once table keeps at most 256 keys, oldest dropped first (`HostGitDedupe`).
    /// - `oncePerRun` kinds: the kind only (the ignored global config).
    static func noticeKey(_ notice: HostGitNotice) -> String {
        let repository = notice.commonDirectory ?? notice.workTree ?? "-"
        let kind = notice.kind.rawValue
        switch notice.kind.repetition {
        case .oncePerRun:
            return "once\u{1F}\(kind)"
        case .oncePerRepository:
            return "once\u{1F}\(repository)\u{1F}\(kind)\u{1F}\(keyPart(notice.detail))"
        case .everyInterval:
            let detail = keyPart(notice.detail)
            let verb = notice.kind.textVerb(notice.verb)
            let keys = notice.redactedKeys.sorted().joined(separator: "\u{1E}")
            let key = "\(repository)\u{1F}\(kind)\u{1F}\(detail)\u{1F}\(verb)\u{1F}\(keys)"
            // Round 6e (review B6): a refused commit is about ONE chat's worktree, and its banner names that folder; a
            // second chat's refusal in the same project must show too, so the key carries the work tree (the table
            // stays bounded at 256 keys).
            guard notice.kind == .operationInProgress else { return key }
            return key + "\u{1F}" + (notice.workTree ?? "-")
        }
    }

    /// `-` for nil or empty; the text when it is 1 to 40 ASCII letters, digits, `.`, `_` and `-`; `?` otherwise.
    private static func keyPart(_ text: String?) -> String {
        guard let text, !text.isEmpty else { return "-" }
        guard text.utf8.count <= 40 else { return "?" }
        let plain = text.utf8.allSatisfy { byte in
            switch byte {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x2D: return true
            default: return false
            }
        }
        return plain ? text : "?"
    }
}

/// How often a notice kind may show (round 6d).
enum HostGitNoticeRepetition: Sendable, Equatable {
    /// At most once per `HostGitNotices.dedupeInterval` per key (the rule of section 3.10).
    case everyInterval
    /// Once per repository while the app runs (T8, T9: told once, not on every commit).
    case oncePerRepository
    /// Once while the app runs (H2-3: the global config is the user's, not a repository's).
    case oncePerRun
}

extension HostGitNotice.Kind {
    /// How often a notice of this kind may show.
    var repetition: HostGitNoticeRepetition {
        switch self {
        case .hooksSkipped, .signingSkipped, .confinementUnavailable: return .oncePerRepository
        case .globalConfigIgnored: return .oncePerRun
        case .configRefused, .locationRefused, .localRemote, .identityChanged, .lfsMissing, .unsupportedLayout,
             .indexRefused, .profileUnavailable, .repositoryFilter, .excludesOutside, .partialClone, .stashGitlink,
             .mergeGitlink, .autostashPresent, .operationInProgress, .gitProtocolRemote, .linkedFolder, .setupReplaced,
             .indexRecovered, .confinedRefusal:
            return .everyInterval
        }
    }

    /// True for a notice that reports a repair, not a refusal: the presenter should not replace a banner already showing
    /// with it (`indexRecovered`, M32).
    var isLowPriority: Bool {
        self == .indexRecovered
    }

    /// The part of `verb` that selects this kind's text, for the de-duplication key: the fixed phrase or verb the text
    /// uses, or `-` when the text does not depend on the verb.
    func textVerb(_ verb: String) -> String {
        switch self {
        case .locationRefused, .setupReplaced:
            return verb == "init" || verb == "clone" ? verb : "-"
        case .stashGitlink:
            return verb == "merge" || verb == "pull" ? "merge" : "stash"
        case .autostashPresent:
            return HostGitRefusal.autostashAction(verb)
        case .operationInProgress:
            // Round 6e (review B1): `branch` is the unexpected-HEAD refusal (M17b), a text of its own.
            if verb == HostGitUnexpectedHead.noticeVerb { return verb }
            // Round 6g (review RD, RD6f-4): `branch-after` is the refusal after a porcelain call (M17c), its own text.
            if verb == HostGitUnexpectedHead.afterCallNoticeVerb { return verb }
            // Round 6h (review Z, Z6g-19): `branch-moved` is M17c's other cause, its own text.
            if verb == HostGitUnexpectedHead.branchMovedNoticeVerb { return verb }
            return HostGitPendingOperation(rawValue: verb)?.rawValue ?? "-"
        case .partialClone:
            switch verb {
            case "checkout", "switch", "restore", "read-tree": return "checkout"
            case "merge", "pull": return "merge"
            case "rebase", "cherry-pick", "revert", "reset", "stash", "worktree": return verb
            default: return "-"
            }
        case .configRefused, .localRemote, .identityChanged, .lfsMissing, .unsupportedLayout, .indexRefused,
             .profileUnavailable, .repositoryFilter, .excludesOutside, .mergeGitlink, .hooksSkipped, .signingSkipped,
             .globalConfigIgnored, .gitProtocolRemote, .linkedFolder, .indexRecovered, .confinementUnavailable,
             .confinedRefusal:
            return "-"
        }
    }
}

/// Round 6d: the banner texts (section 3.10) of the new notice kinds and the corrected texts of existing ones, for
/// `AppStore.hostGitNoticeText` (`HostGitNoticeWording` in `AppStore+HostGit.swift`) to ask first: where this returns a
/// text it replaces the wording's own; where it returns nil the wording's own text stands. Pure. Each text takes from the
/// notice only fixed codes, a checked remote or extension name, and the verb to select a fixed phrase; never a path, hash,
/// URL or value. The plan's number is in each comment.
enum HostGitNoticeTexts {
    /// The text of `notice`, or nil where this round changed nothing. `subject` is “<display name>” or "this repository";
    /// `ownTools` is F3's sentence with its leading space for a project that is not Nucleic Control, else "".
    static func text(_ notice: HostGitNotice, subject: String, ownTools: String) -> String? {
        let detail = notice.detail ?? ""
        // Round 6i (H3-D175): the repository's hash decides the agent route of every text that names a command for the
        // chat's agent (the runner hashes the same canonical common directory it posts).
        // Round 6j (H3-D188, S6i-1): with no common directory (every resolver failure) the route key of the notice's work
        // tree stands in for it: a folder outside every agent-writable folder gets no command.
        let repositoryHash = notice.commonDirectory.map { HostGitNotices.repositoryHash(commonDirectory: $0) }
            ?? notice.workTree.flatMap { HostGitRefusal.routeKey(forWorkTree: $0) }
        switch notice.kind {
        case .locationRefused:
            // Part J's `init` and `clone` texts stand; so do M3 (`pointer-mismatch`) and the text for no or an unknown code.
            guard notice.verb != "init", notice.verb != "clone",
                  let refusal = HostGitLocationRefusal(detailCode: detail), refusal != .pointerMismatch
            else { return nil }
            return location(refusal, subject: subject, ownTools: ownTools, repositoryHash: repositoryHash)
        case .unsupportedLayout:
            // M8, corrected (T3).
            return HostGitLocationRefusal.unsupportedLayout.text(subject: subject)
        case .profileUnavailable:
            return profileUnavailable(detail: detail, keys: notice.redactedKeys, subject: subject)
        case .excludesOutside:
            // M27 for the user's own file (T4); M35 for its unplaceable spelling (round 6e, A2-7); M11b's text stands
            // otherwise.
            switch HostGitProfileFailure(rawValue: detail) {
            case .usersExcludesInsideRoot?:
                return HostGitRefusal.usersExcludesInsideRootText(subject: subject)
            case let form? where form == .usersExcludesFileForm || form == .usersAttributesFileForm:
                return HostGitRefusal.usersFileFormText(form, subject: subject)
            default:
                return nil
            }
        case .stashGitlink:
            // M14 and M14b, corrected (R6-5).
            if notice.verb == "merge" || notice.verb == "pull" { return HostGitRefusal.mergeWithGitlinkText(subject: subject) }
            return HostGitRefusal.stashWithGitlinkText(subject: subject)
        case .mergeGitlink:
            return HostGitRefusal.mergeWithGitlinkText(subject: subject)
        case .autostashPresent:
            // Round 6e (review B5): the folder to act in, the notice's work tree (the runner posts the call's work tree, or
            // its git directory without one); shown by `HostGitRefusal.autostashPlace` (last component, escaped, bounded).
            return HostGitRefusal.autostashText(
                verb: notice.verb, subject: subject, folder: notice.workTree, repositoryHash: repositoryHash)
        case .operationInProgress:
            // Round 6e (review B5, B6): the worktree's folder (its last component, escaped and bounded) when the
            // notice carries it; M17b for the unexpected-HEAD refusal (verb `branch`, review B1).
            let folder = notice.workTree.map { HostGitRefusal.folderName(of: $0) }
            let occasion = HostGitCommitOccasion(rawValue: detail) ?? .snapshot
            if notice.verb == HostGitUnexpectedHead.noticeVerb {
                return HostGitRefusal.unexpectedHeadText(occasion: occasion, subject: subject, folder: folder)
            }
            // Round 6g (review RD, RD6f-4): M17c for the refusal after a porcelain call (verb `branch-after`).
            if notice.verb == HostGitUnexpectedHead.afterCallNoticeVerb {
                return HostGitRefusal.unexpectedHeadAfterCallText(occasion: occasion, subject: subject, folder: folder)
            }
            // Round 6h (review Z, Z6g-19): M17c for a branch moved while git ran (verb `branch-moved`).
            if notice.verb == HostGitUnexpectedHead.branchMovedNoticeVerb {
                return HostGitRefusal.unexpectedHeadAfterCallText(
                    occasion: occasion, subject: subject, folder: folder, branchMoved: true)
            }
            return HostGitRefusal.operationInProgressText(
                HostGitPendingOperation(rawValue: notice.verb) ?? .merge, occasion: occasion, subject: subject,
                folder: folder)
        case .hooksSkipped:
            return hooksSkipped(detail: detail, verb: notice.verb, subject: subject)
        case .signingSkipped:
            return signingSkipped(detail: detail, subject: subject)
        case .globalConfigIgnored:
            return globalConfigIgnored(subject: subject)
        case .gitProtocolRemote:
            return HostGitRefusal.gitProtocolRemoteText(remoteName: detail)
        case .linkedFolder:
            return HostGitRefusal.linkedFolderText(HostGitLinkedFolderStep(rawValue: detail) ?? .chatStart, subject: subject)
        case .setupReplaced:
            // Round 6e (review A1, S3-3): detail `before-spawn` is M31b (git never ran).
            return HostGitRefusal.setupDestinationReplacedText(
                HostGitSetupVerb(rawValue: notice.verb) ?? .initialise,
                beforeSpawn: detail == HostGitRefusal.setupBeforeSpawnDetail)
        case .indexRecovered:
            return indexRecovered(detail: detail, subject: subject)
        case .confinementUnavailable:
            // M117 (round SB1); a code this build does not know reads as the generic "not working" reason.
            return confinementUnavailableText(HostGitConfinementUnavailable(rawValue: detail) ?? .selfTestFailed, subject: subject)
        case .confinedRefusal:
            // M118 (round SB1, interim): the notice carries no half-done state; the refusal's own text names it.
            return confinedRefusalText(
                markers: [], subject: subject, folder: nil, repositoryHash: repositoryHash)
        case .configRefused, .localRemote, .identityChanged, .lfsMissing, .indexRefused, .repositoryFilter, .partialClone:
            return nil
        }
    }

    /// M3's variants and the new location texts by cause (T1, T2, rules 1 and 5), with F3's sentence where the cause is
    /// something in the git folder that the user's own git would also read (as M3's variant had it).
    /// Round 6i (H3-D175): `repositoryHash` (defaulted, last) decides the agent route (`HostGitLocationRefusal.text`).
    static func location(
        _ refusal: HostGitLocationRefusal, subject: String, ownTools: String, repositoryHash: String? = nil
    ) -> String {
        let text = refusal.text(subject: subject, repositoryHash: repositoryHash)
        switch refusal {
        case .gitEntryNotRegular, .linkBelowRoot, .pointerMismatch:
            return text + ownTools
        case .sharedObjectStore, .tooManyRefs, .tooManyPacks, .reftable, .symbolicBranch, .separateGitDirectory,
             .unsupportedLayout, .noRepository, .lfsStoreTooLarge, .unreadableState, .readTimedOut:
            return text
        }
    }

    /// M11 with its corrected reasons and closing sentences (T5, T6, M26), and M27; nil for the reasons whose banner is
    /// unchanged (the wording's own text stands).
    static func profileUnavailable(detail: String, keys: [String], subject: String) -> String? {
        guard let failure = HostGitProfileFailure(rawValue: detail) else { return nil }
        let opening = "Nucleic paused git in \(subject): it couldn't prepare the private copy of git settings it runs git "
            + "with, so it didn't run git there"
        switch failure {
        case .unknownExtension:
            // T6: named when the poster passes `extensions.<name>` among the keys.
            return HostGitRefusal.unknownExtensionText(name: extensionName(in: keys), subject: subject)
        case .buildFailed:
            return opening + " (\(HostGitRefusal.reason(failure))). Nucleic tries again on the next git call; if this "
                + "keeps happening, check that the disk has free space."
        case .repositoryBusy:
            // M26 (T5).
            return opening + " (\(HostGitRefusal.reason(failure))). Change counts, commits and new chats for this "
                + "project wait until it has finished; try again then."
        case .usersExcludesInsideRoot:
            return HostGitRefusal.usersExcludesInsideRootText(subject: subject)
        case .usersExcludesFileForm, .usersAttributesFileForm:
            // M35 (round 6e, A2-7).
            return HostGitRefusal.usersFileFormText(failure, subject: subject)
        case .dataRootExposed, .unreadableConfig, .unwritableEntry, .tooManyFilters, .excludesOutsideRepository:
            return nil
        }
    }

    /// The extension's name from a key `extensions.<name>` (git lists keys in lower case), when it is 1 to 40 ASCII
    /// letters, digits and `-`; nil otherwise.
    static func extensionName(in keys: [String]) -> String? {
        let prefix = "extensions."
        for key in keys where key.utf8.starts(with: prefix.utf8) {
            let name = String(decoding: Array(key.utf8.dropFirst(prefix.utf8.count)), as: UTF8.self)
            let plain = !name.isEmpty && name.utf8.count <= 40 && name.utf8.allSatisfy { byte in
                switch byte {
                case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2D: return true
                default: return false
                }
            }
            if plain { return name }
        }
        return nil
    }

    /// M18 (T8): detail `repository` (or none) or `global`; verb `push` or anything else (a commit).
    ///
    /// Round 6e (review A2, A2-8): neutral about what was done. The builder posts it when it BUILDS a profile (verb
    /// `commit`, whatever call caused the build, a status refresh included), and once per repository, so a text saying
    /// "Nucleic committed in …" could be the first and only one a user who never committed through Nucleic sees. The text
    /// now states what holds at build time, for commits and pushes alike; `verb` no longer changes it.
    static func hooksSkipped(detail: String, verb: String, subject: String) -> String {
        if detail == "global" {
            return "Nucleic's own git does not run the git hooks your global `core.hooksPath` names (for example "
                + "pre-commit or pre-push checks) when it commits or pushes in \(subject). Hooks run programs on files "
                + "agents can change, so Nucleic never runs them. Your own git still runs them; CI should too."
        }
        return "Nucleic's own git does not run the git hooks of \(subject) (for example pre-commit or pre-push checks) "
            + "when it commits or pushes there. Agents can change hooks and the files they read, so Nucleic never runs "
            + "them. Your own git still runs them; CI should too."
    }

    /// M19 (T9): detail `unsigned` (or none), `no-key`, `no-program` or `global-key`. Round 6e (review A1, S1-1): a commit
    /// is left unsigned only when it would fail under the user's global settings (`HostGitHardening.signingPlan`), so
    /// every unsigned text says so; `unsigned` is the wording for a repository that names its own key or program (the
    /// one use of the repository's names), `no-key` and `no-program` for one that names none.
    static func signingSkipped(detail: String, subject: String) -> String {
        let howTo = "set it in your global git config, for example in an `[includeIf \"gitdir:…\"]` section for this "
            + "folder."
        switch detail {
        case "global-key":
            return "Nucleic signed its commit in \(subject) with the key from your global git config, not the one this "
                + "repository's own git config names: Nucleic doesn't use a repository's own signing settings in a "
                + "project agents can change. To sign with that key, " + howTo
        case "no-key":
            return "Nucleic made its commit in \(subject) unsigned: your global git config turns signing on with the "
                + "ssh format but names no key (`user.signingKey`) and no `gpg.ssh.defaultKeyCommand`, so git couldn't "
                + "have signed it. To have Nucleic sign there, set one of them in your global git config."
        case "no-program":
            return "Nucleic made its commit in \(subject) unsigned: your global git config turns signing on, but Nucleic "
                + "found no signing program for its format (`gpg`, `gpgsm` or `ssh-keygen`) outside the folders agents "
                + "can change, so git couldn't have signed it. To have Nucleic sign there, install the program or name "
                + "it in your global git config (`gpg.program`, `gpg.x509.program` or `gpg.ssh.program`)."
        case "conditional-include":
            // M36 (round 6f, S2-4; round 6g, H3-D133 revised: Nucleic reads the user's settings without the repository's).
            return "Your global git config includes a file only for some repositories (an `[includeIf "
                + "\"hasconfig:…\"]` or `[includeIf \"onbranch:…\"]` section). In \(subject), a repository agents can "
                + "change, Nucleic reads your settings without the repository's own: a `hasconfig:` section never matches "
                + "this repository's remotes there, and an `onbranch:` section follows the branch checked out there, which "
                + "agents can change. So that file's settings, such as a signing key, may not apply to Nucleic's commits "
                + "there as you intend. To make that choice yours, use an `[includeIf \"gitdir:…\"]` section for this "
                + "folder instead."
        case "pinned-identity":
            // M45 (round 6g, review RB, RB6f-1; H3-D127 revised; round 6h, Y6g-6: the identity stays the project's own).
            return "Nucleic signs its commits in \(subject) with the key of the email address your own git config gives "
                + "for this folder, but each commit carries the name and email address this project's own git config "
                + "names, which agents can change in a project like this. So a commit can carry your signature next to an "
                + "identity you didn't choose, and if you have no key for that address of yours, the commit fails. To "
                + "choose which of your keys signs here, set `user.email` (and `user.signingKey`) for this folder in your "
                + "own git config with an `[includeIf \"gitdir:…\"]` section; the identity the commits carry stays the "
                + "project's own while its git config names one."
        default:
            return "Nucleic made its commit in \(subject) unsigned: your global git config turns signing on but gives "
                + "git no key or program it can sign with here, and this repository's own git config names a signing key "
                + "or signing program, which Nucleic doesn't use in a project agents can change. To have Nucleic sign "
                + "there, " + howTo
        }
    }

    /// M20 (H2-3). `subject` names the project the link leads into.
    /// Round 6h (RA-2): no longer advises moving the file out and linking to it (that imports a file agents could change).
    static func globalConfigIgnored(subject: String) -> String {
        "Nucleic doesn't read your global git config: it is reached through a link into \(subject), a folder agents can "
            + "change. Until your global git config is a file outside every folder agents work in, Nucleic's git runs "
            + "without your name, email and other global settings, so its commits may carry no name or the wrong one. "
            + "Agents could have changed that file while it was there: check its content before you use it again."
    }

    /// M32 (delta review 7 F3): detail `completed` or `rolled-back` (anything else: the general line). Round 6g (H3-D142):
    /// no `git status` (it runs the filters the repository names); the changes Nucleic lists instead.
    static func indexRecovered(detail: String, subject: String) -> String {
        switch detail {
        case "completed":
            return "Nucleic finished an interrupted update of the git index of \(subject)."
        case "rolled-back":
            return "Nucleic undid an interrupted update of the git index of \(subject), so the index is as it was before "
                + "that update; check the changes Nucleic lists there before you commit."
        default:
            return "Nucleic repaired an interrupted update of the git index of \(subject); check the changes Nucleic lists "
                + "there before you commit."
        }
    }

    /// M33 (delta review 9 F4): the caption under the project settings' sandbox toggle. The one source: the sheet shows
    /// it through `HostGitSettingsCaption.sandbox` (below, public: the app target cannot see this internal enum). True
    /// while a saved sandbox value ends the exemption for good and Save stores one only when a sandbox field changed
    /// (`AppStore.projectSandboxToStore`); change both together.
    static let sandboxSettingsCaption = "Once sandbox settings have been saved for a project, Nucleic's own git no longer "
        + "uses that repository's own ssh command, credential helper or signing settings, for good (your global ones "
        + "still apply). Saving other settings doesn't do this."

    /// M48 (round 6g, decision l, H3-D149): the Remotes card's note for a project whose folder lies inside an
    /// agent-writable root (`AppStore.hostGitIgnoresRepositoryRoutes(root:)`). Shown also when the repository has no push
    /// URL or rewrite of its own (the card cannot tell without reading the repository's config outside the profile).
    static let repositoryRoutesCaption = "In this project Nucleic's own git doesn't use the repository's own push URLs "
        + "or URL rewrites (`pushurl`, `insteadOf`, `pushInsteadOf`, `lfs.pushurl`), because agents can change them: it "
        + "fetches and pushes with the first URL shown here and the rules in your global git config. Git LFS files can "
        + "still go elsewhere: to the Git LFS server that the repository's settings or the project's `.lfsconfig` file "
        + "name, if they name one."
}

/// The caption text the settings sheet shows, from the one source `HostGitNoticeTexts.sandboxSettingsCaption`.
public enum HostGitSettingsCaption {
    public static let sandbox = HostGitNoticeTexts.sandboxSettingsCaption
    /// Round 6g (M48): the Remotes card's note, from the one source `HostGitNoticeTexts.repositoryRoutesCaption`.
    public static let repositoryRoutes = HostGitNoticeTexts.repositoryRoutesCaption

    // H3 landing 1b (the origin pin): the texts the app target shows (M100 to M109), each from its one source in
    // `HostGitNoticeTexts`. Every address passes through `HostGitOriginPinRules.shownForm`: never a raw URL.
    public static func originPinSheetTitle(project: String) -> String { HostGitNoticeTexts.pinSheetTitle(project: project) }
    public static let originPinSheetMessage = HostGitNoticeTexts.pinSheetMessage
    /// `address` is the address the repository's own settings name (nil: none) and `remoteName` that remote's `name` (already shown, quoted).
    public static func originPinRepositoryNames(address: String?, remoteName: String?) -> String {
        HostGitNoticeTexts.pinRepositoryNames(address: address, remoteName: remoteName)
    }
    public static func originPinUsersRewrite(host: String) -> String { HostGitNoticeTexts.pinUsersRewrite(host: host) }
    /// M100c: `address` is the shown form of the Git LFS address the checkbox stores (no password), host in bold.
    public static func originPinLFSCheckbox(address: String) -> String { HostGitNoticeTexts.pinLFSCheckbox(address: address) }
    /// M111: shown under the checkbox when the file also names a different upload server, which Nucleic will not use.
    public static let originPinLFSOtherUploadServer = HostGitNoticeTexts.pinLFSOtherUploadServer
    /// M112: the card's note when the repository's `.lfsconfig` names a Git LFS address and the pin stores none.
    public static let originPinLFSNotStored = HostGitNoticeTexts.pinLFSNotStored
    /// M115: the note for a `.lfsconfig` Git LFS server that cannot be offered, with `reason`.
    public static func originPinLFSCannotBeUsed(reason: String) -> String { HostGitNoticeTexts.pinLFSCannotBeUsed(reason: reason) }
    /// M116: the sheet's "keep" control for the Git LFS address the pin already stores (`address`: its shown form).
    public static func originPinLFSKeepStored(address: String) -> String { HostGitNoticeTexts.pinLFSKeepStored(address: address) }
    /// M113: Publish to GitHub's refusal for a project that has an address confirmed.
    public static let originPinPublishRefused = HostGitNoticeTexts.pinPublishRefused
    public static func originPinRequired(project: String, action: HostGitOriginPinRequired.Action) -> String {
        HostGitNoticeTexts.pinRequired(project: project, action: action)
    }
    public static func originPinDiffers(remoteName: String, repositoryAddress: String, pinnedAddress: String) -> String {
        HostGitNoticeTexts.pinDiffers(
            remoteName: remoteName, repositoryAddress: repositoryAddress, pinnedAddress: pinnedAddress)
    }
    public static let originPinRepositoryRemoteRow = HostGitNoticeTexts.pinRepositoryRemoteRow
    public static let originPinRemotesReadOnly = HostGitNoticeTexts.pinRemotesReadOnly
    public static func originPinProblem(_ problem: HostGitPinnedURLProblem, withoutPassword: String? = nil) -> String {
        HostGitNoticeTexts.pinProblem(problem, withoutPassword: withoutPassword)
    }
    /// M106: the card's note, true with and without an address, and about the Git LFS server that is used.
    public static func originPinCardNote(hasPin: Bool, lfsServerStored: Bool) -> String {
        HostGitNoticeTexts.pinCardNote(hasPin: hasPin, lfsServerStored: lfsServerStored)
    }
    public static func originPinCloneUnconfirmed(project: String, device: String) -> String {
        HostGitNoticeTexts.pinCloneUnconfirmed(project: project, device: device)
    }
    public static func originPinPublishNote(address: String) -> String { HostGitNoticeTexts.pinPublishNote(address: address) }
}

extension HostGitNoticeTexts {
    /// Round 6d, 6e (review C-11, the reviewer's rule): the file of folders remembered as agent-writable was found
    /// damaged (or its folder is not one Nucleic may trust). The state stands until the user removes what `remove` names
    /// from `folder` (Nucleic's own data folder, `<data folder>/host-git`) and restarts; with nothing to remove the folder
    /// itself is the problem. A name is shown only when it is plain ASCII (letters, digits, `.`, `-`, `_`; at most 80);
    /// any other is counted. The folder is shown as the app's data folder spells it.
    static func rememberedRootsDamaged(folder: String, remove: [String]) -> String {
        let lead = "Nucleic can't trust its list of folders that agents can write (the folders of projects you deleted, "
            + "and of chats that moved between your Macs), so its own git treats every project as one agents can write: "
            + "it doesn't use a repository's own ssh command, credential helper or signing settings (your global ones "
            + "still apply). "
        let place = "\u{201C}\(folder)\u{201D}"
        guard !remove.isEmpty else {
            return lead + "Its folder \(place) isn't a folder of yours that only you can change. This stays so until it "
                + "is (not a link, owned by you, writable only by you) and you restart Nucleic."
        }
        let plain = remove.filter { name in
            !name.isEmpty && name.utf8.count <= 80 && name.utf8.allSatisfy { byte in
                (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
                    || byte == 0x2E || byte == 0x2D || byte == 0x5F
            }
        }
        var named = plain.map { "\u{201C}\($0)\u{201D}" }.joined(separator: ", ")
        let others = remove.count - plain.count
        if others > 0 {
            named += (named.isEmpty ? "" : " and ") + "\(others) other file\(others == 1 ? "" : "s") named "
                + "\u{201C}remembered-roots.json.damaged-…\u{201D}"
        }
        return lead + "This stays so until you remove \(named) from the folder \(place) and restart Nucleic. Removing "
            + "it means the folders that list named count as yours again; keep it while you're unsure."
    }
}

/// Round 6d: texts of the git recovery view (`AppStore+GitRecovery.swift`) for records the app did not act on.
/// Round 6i: public only for the End Rebase confirmation (M72, M73), which the app target's view shows; every other member
/// stays internal.
public enum HostGitRecoveryTexts {
    /// M30 (delta review 7 F8, honest-use review H2-8): the action that deletes the rejected record.
    static let discardAction = "Discard"

    /// M30b: the label in front of free text taken from a record (`attention.reason`, `stash.retainedReason`,
    /// `promotion.note`). Whoever can write the repository can write that text, so it never reads as the app's words.
    static let recordedLabel = "recorded in the repository:"

    /// M30: a record found in the repository failed the app's checks and was not acted on.
    static func rejectedRecord(subject: String) -> String {
        "A record of an interrupted git operation in \(subject) failed Nucleic's checks, so Nucleic didn't act on it. "
            + "Agents can write such records, so what it says may not come from Nucleic. Choose \(discardAction) to "
            + "remove the record; that changes no branch and no file of yours."
    }

    /// `text` from a record as the view may show it: `recordedLabel`, then the text in quotation marks with every control
    /// character (line breaks included) as a space, trimmed, at most 200 characters (then `…`). Nil when nothing is left.
    static func recorded(_ text: String) -> String? {
        var cleaned = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            let control = scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029
            cleaned.append(control ? Unicode.Scalar(UInt8(0x20)) : scalar)
        }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let shown = trimmed.count > 200 ? String(trimmed.prefix(200)) + "…" : trimmed
        return "\(recordedLabel) “\(shown)”"
    }

    /// M16b (delta review 8 F1, section 7 rule 3): recovery after a crash found an autostash and did not abort the merge.
    /// Round 6e (review B5): `folder`, when given (`HostGitRefusal.folderName(of:)`), names the worktree the merge is in,
    /// so the user runs the command there; nil keeps the round-6d text. The app's own merges are no longer left this way
    /// (`HostGitPlumbingCommit.endAppMerge`); this text remains for a caller that still aborts with `merge --abort`.
    /// Round 6i (T6h-14): the agent of the chat that works there (only that chat has the folder mounted); (H3-D175)
    /// `repositoryHash` (defaulted, last; no caller today, so nil: the whole text, whose bytes the journal's settle
    /// compares) decides the agent route.
    static func autostashKept(subject: String, folder: String? = nil, repositoryHash: String? = nil) -> String {
        let place = folder.map { " (the folder \($0))" } ?? ""
        let there = folder == nil ? "" : ", in that folder,"
        // Round 6e (review B, B5; E1): `git merge --quit` first, which only stores the set-aside changes; `--continue`
        // and `--abort` would apply them.
        // Round 6h (H3-D159, replacing round 6f's and 6g's guarded commands for the user): the command is for the agent
        // of one of the project's chats, in its sandbox (no caller runs `merge --abort` today: a fallback text).
        let first = "Nucleic didn't abort the interrupted merge in \(subject)\(place) by itself: git set changes aside "
            + "there (an autostash), and aborting would bring them back in a repository agents can change."
        let rest = "To end the merge without bringing them back, ask the agent of the chat that works there\(there) "
            + "\(HostGitRefusal.agentCommandLead)`git merge --quit`. The changes then stay in the repository's stash "
            + "list, where the agent can show them or bring them back. \(HostGitRefusal.agentSandboxReason) Nucleic "
            + "checks again on the next launch."
        return HostGitRefusal.withAgentRoute(first + " " + rest, whatHappened: first, repositoryHash: repositoryHash)
    }

    /// M16b for a rebase (round 6e, review B5): a stopped rebase of a ship has no abort that only stores its autostash,
    /// so recovery leaves it for the user and says where (`folder`, when given) and how.
    /// Round 6e (wiring, E1's note; round 6h: now the app's End Rebase runs it): `rebase --quit` only STORES the
    /// autostash (measured, 2.47.3: "Autostash exists; creating a new stash entry", the branch not moved, HEAD left
    /// detached where the rebase stopped), while `--continue` and `--abort` would apply it.
    static func rebaseAutostashKept(subject: String, folder: String? = nil) -> String {
        let place = folder.map { " (the folder \($0))" } ?? ""
        // Round 6h (H3-D159, H3-D170): the way out is the app's own action End Rebase on the recovery item that shows
        // this text (`rebase --quit` through the runner, then `symbolic-ref` of HEAD); no command for the user.
        // Round 6i (M16b-rebase'): deferred records are listed at launch only, so the item may appear after the next start.
        return "Nucleic didn't abort the interrupted rebase in \(subject)\(place) by itself: git set changes aside there "
            + "(an autostash), and aborting would bring them back in a repository agents can change. Choose "
            + "\(endRebaseAction) on its item in the list of interrupted git operations (the item appears there after "
            + "Nucleic's next start if it isn't there yet): Nucleic then ends the rebase without bringing the changes "
            + "back (they stay in the repository's stash list) and puts the folder back on its branch without changing "
            + "any file. The files stay as the stopped rebase left them: the chat's agent can resolve or undo them, and "
            + "the chat can't ship until it has."
    }

    /// M52 (round 6h, H3-D170): the recovery action that ends a rebase stopped with an autostash.
    static let endRebaseAction = "End Rebase"

    // MARK: Round 6i (H3-D180; T6h-4, T6h-6, T6h-12): End Rebase's confirmation, outcomes and rows

    /// M72: the title of End Rebase's confirmation. `chat` is the chat's title as recorded (raw: it is bounded here by
    /// `HostWriteTexts.boundedData(_:limit: 60)`). Public: the app target's view shows it. Round 6j (M72', T6i-S1): when
    /// the bounded title is empty or only white space the title is "End the stopped rebase in this chat?".
    public static func endRebaseConfirmTitle(chat: String) -> String {
        let shown = HostWriteTexts.boundedData(chat, limit: 60)
        guard !shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "End the stopped rebase in this chat?"
        }
        return "End the stopped rebase in the chat \u{201C}\(shown)\u{201D}?"
    }

    /// M73: the text of End Rebase's confirmation. `folder` is the recorded worktree path, raw (or its last component):
    /// its last component is shown through `GitRecoveryText.name` (escaped, bounded). Its buttons: M52 "End Rebase" and
    /// SwiftUI's "Cancel" (`role: .cancel`, the default action). Public: the app target's view shows it.
    public static func endRebaseConfirmText(folder: String) -> String {
        "Nucleic ends the rebase in the folder \u{201C}\(GitRecoveryText.name(HostPathBytes.lastComponent(folder)))"
            + "\u{201D} without bringing back the changes git set aside (they stay in the repository's stash list) and "
            + "points the folder back at its branch. No file in the folder changes; the chat's agent can then resolve or "
            + "undo what the rebase left."
    }

    /// M74: End Rebase refused: not a chat worktree Nucleic set up for this branch, or not the rebase the item describes.
    /// Round 6j (M74'; T6i-1, T6i-14): no "in its sandbox" (the chat may run on the Mac), and public: the recovery list's
    /// view says it too when no target was found.
    public static let endRebaseRefusedText = "Nucleic didn't end the rebase: the folder this item names is not a chat "
        + "worktree Nucleic set up for this branch, or the rebase in progress there is no longer the one this item "
        + "describes. Nothing was changed. Choose Acknowledge to remove the item; the chat's agent can end its own "
        + "rebase."

    /// M75: the rebase ended (`rebase --quit`) but HEAD was not put back on its branch. `reason` raw: escaped and bounded
    /// here (`GitRecoveryText.escaped(_:limit: 2000)`). Round 6j (M75', T6i-1, T6i-7): the bound is 2000 (the app's own
    /// refusal texts are never cut, so an agent command is never separated from its reason; git's words are bounded by
    /// M83 already), and no "in its sandbox".
    static func endRebaseHeadNotRestoredText(reason: String) -> String {
        "Nucleic ended the rebase (the set-aside changes are in the repository's stash list), but couldn't put the folder "
            + "back on its branch: \(GitRecoveryText.escaped(reason, limit: 2000)). The chat's agent can switch it back."
    }

    /// M76: the rebase ended but the item could not be marked settled.
    static let endRebaseNotAcknowledgedText = "Nucleic ended the rebase, but couldn't mark this item as settled. Choose "
        + "Acknowledge, or restart Nucleic."

    /// M76b (round 6j, review T W-2, H3-D212): what M76 says after M75' (the one that follows "Nucleic ended the rebase"
    /// already), with its leading space: appended to M75' when both apply. Public: the recovery list's store joins it.
    public static let endRebaseAlsoNotAcknowledgedText = " Nucleic also couldn't mark this item as settled: choose "
        + "Acknowledge, or restart Nucleic."

    /// M77: the record names no usable branch; refused before anything runs. Round 6j (M77'): no "in its sandbox".
    static let endRebaseNoBranchText = "Nucleic didn't end the rebase: this item names no branch Nucleic can point the "
        + "folder back at, so ending it would leave the folder on no branch. Nothing was changed. The chat's agent can end "
        + "the rebase."

    /// M79: the row of an `endsRebase` item (its own short summary). `source` is the record's source branch, raw: shown
    /// through `GitRecoveryText.escaped(_:limit: 60)` (round 6j, M79', review T W-5: was `GitRecoveryText.name`, 120), so
    /// the row stays under 330 characters (round 6k, RJ5-10: up to 311 with a 60-character name and its "…").
    static func endRebaseSummary(source: String) -> String {
        "A ship's rebase of \(GitRecoveryText.escaped(source, limit: 60)) stopped in its chat's folder with changes set "
            + "aside. End Rebase ends it without bringing them back (they stay in the repository's stash list) and puts the "
            + "folder back on its branch; the files stay as they are for the chat's agent."
    }

    /// M90: the row of an `endsRebase` item whose folder no recorded chat has (End Rebase is not offered). `source` raw,
    /// through `GitRecoveryText.escaped(_:limit: 60)`. Round 6j (M90', T6i-6): the folder may be the project's own (no
    /// chat works there, and there is a way out), so it names no "chat that works in that folder" and says Acknowledge
    /// removes the item. Round 6k (M90'', W6-4, the owner's choice): "the folder of one of this project's chats" in place
    /// of "one of this project's chat worktrees".
    static func endRebaseNoChatSummary(source: String) -> String {
        "A ship's rebase of \(GitRecoveryText.escaped(source, limit: 60)) stopped with changes set aside in a folder that "
            + "isn't the folder of one of this project's chats, so Nucleic offers no action for it. If it is the project's "
            + "own folder, ask the agent of one of this project's chats to end the rebase there; then choose Acknowledge to "
            + "remove the item."
    }

    /// M49a (round 6g, review RD, RD6f-7; H3-D136 revised): the journal folder itself could not be read, so no store
    /// action can act on it safely; the text gives the way out. `reason` is escaped by the caller.
    /// Round 6h (review Z, Z6g-13): a Finder step on the one item `nucleic-operations` (Finder moves a link, not its
    /// target).
    static func journalFolderUnreadable(reason: String) -> String {
        "Nucleic can't read the folder that holds its records of interrupted git operations in this repository "
            + "(\(reason)), so its git operations here wait. It is the item named `nucleic-operations` in the "
            + "repository's `.git` folder. If you didn't make it that way, move that one item to the Trash: in Finder "
            + "choose Go \u{25B8} Go to Folder\u{2026}, go to the repository's `.git` folder, and drag "
            + "`nucleic-operations` to the Trash (if it is a link, Finder moves the link, not the folder it points to). "
            + "Then restart Nucleic. Records of interrupted operations in it are then lost; changes they set aside stay "
            + "in the repository's stash list."
    }

    /// M49c (round 6h; W6's 6g note): as M49b, for a record written by a newer version of Nucleic.
    static let journalEntryChangedNewerBuild = "A record of an interrupted git operation in this repository, written by "
        + "a newer version of Nucleic, changed after Nucleic listed it, so Nucleic offers no action for it now. Restart "
        + "Nucleic to list it again."

    /// M49b (round 6g, review RD, RD6f-7; H3-D136 revised): a `<name>.json` entry that could not be read changed after it
    /// was listed, so no action is offered for it now.
    static let journalEntryChanged = "A record of an interrupted git operation in this repository couldn't be read, and "
        + "it changed after Nucleic listed it, so Nucleic offers no action for it now. Restart Nucleic to list it again."
}

#if DEBUG
extension HostGitNotices {
    /// Tests only: when set, `log` and `post` record into this capture, with its clock and its own de-duplication state,
    /// instead of writing to the logger or calling the installed sink.
    @TaskLocal static var testCapture: HostGitLogCapture?
}

/// Tests only: a per-task record of host-git log lines and notices (H3-D40: task-local, never process-wide).
final class HostGitLogCapture: @unchecked Sendable {
    private let lock = NSLock()
    private let clock: @Sendable () -> Date
    private var offset: TimeInterval = 0
    private var capturedLines: [(level: String, line: String)] = []
    private var capturedNotices: [HostGitNotice] = []
    private var capturedOrigins: [HostGitCallOrigin] = []
    private var logTimes: [String: Date] = [:]
    private var noticeTimes: [String: Date] = [:]
    /// The keys of the once-only kinds (round 6d), never expiring while the capture lives.
    private var onceTimes: [String: Date] = [:]

    /// `now` is the capture's clock; `advance(by:)` adds to whatever it returns.
    init(now: @escaping @Sendable () -> Date = { Date() }) {
        clock = now
    }

    /// The lines written, in order; `level` is `info`, `notice`, `error` or `fault` (section 3.13's column).
    var lines: [(level: String, line: String)] {
        lock.withLock { capturedLines }
    }

    /// The notices that passed de-duplication, in order.
    var notices: [HostGitNotice] {
        lock.withLock { capturedNotices }
    }

    /// The number of keys `log`'s de-duplication state holds (at most 256).
    var dedupeKeyCount: Int {
        lock.withLock { logTimes.count }
    }

    /// Moves the capture's clock forward.
    func advance(by seconds: TimeInterval) {
        lock.withLock { offset += seconds }
    }

    fileprivate func record(line: String, level: HostGitLogLevel, dedupeKey: String?) {
        lock.withLock {
            if let dedupeKey {
                let now = clock().addingTimeInterval(offset)
                guard HostGitDedupe.admit(key: dedupeKey, now: now, in: &logTimes) else { return }
            }
            capturedLines.append((level: level.rawValue, line: line))
        }
    }

    /// The origin of each notice in `notices` (same order): who started the call that raised it.
    var noticeOrigins: [HostGitCallOrigin] {
        lock.withLock { capturedOrigins }
    }

    fileprivate func record(notice: HostGitNotice, key: String, once: Bool, origin: HostGitCallOrigin) {
        lock.withLock {
            let now = clock().addingTimeInterval(offset)
            let admitted = once
                ? HostGitDedupe.admit(key: key, now: now, in: &onceTimes, interval: .infinity)
                : HostGitDedupe.admit(key: key, now: now, in: &noticeTimes)
            guard admitted else { return }
            capturedNotices.append(notice)
            capturedOrigins.append(origin)
        }
    }
}
#endif

/// The once-only rule of the hooks notice (M18, `hooksSkipped`): it is true and worth knowing once, not at every launch.
/// It is posted once per repository AND hooks setting; what was told is remembered across launches in the app's
/// `UserDefaults`, under ONE key, as a bounded list of hashes (at most `capacity`, oldest dropped). The hash covers the
/// repository's identity (the common directory as the notice key uses it), the detail (`repository` or `global`) and the
/// hooks setting (the `core.hooksPath` value, "" for a hooks folder); no path is ever stored. When a repository's hooks
/// setting changes, its hash is new and the notice is posted again.
enum HostGitHooksNoticeMemory {
    static let defaultsKey = "nucleic.hostGit.hooksNoticesTold"
    static let capacity = 500
    private static let lock = NSLock()

    #if DEBUG
    /// Tests only: the defaults suite to use instead of the app's. Never the real one in a test.
    @TaskLocal static var testDefaults: Injected?

    /// `UserDefaults` is not `Sendable` where the SDK says so; a task-local value must be.
    struct Injected: @unchecked Sendable {
        let defaults: UserDefaults
        init(_ defaults: UserDefaults) { self.defaults = defaults }
    }
    #endif

    /// The hash that stands for one repository and one hooks setting.
    static func hash(repository: String, detail: String, setting: String) -> String {
        let digest = SHA256.hash(data: Data("\(repository)\u{1F}\(detail)\u{1F}\(setting)".utf8))
        return digest.map { byte in
            let hex = String(byte, radix: 16)
            return byte < 0x10 ? "0" + hex : hex
        }.joined()
    }

    /// True when the notice for this repository and hooks setting was not told before; it is then remembered. Where no
    /// defaults are to be used (a test host with no injected suite) it is always true, and the notice's own per-run rule
    /// stands alone.
    static func shouldPost(commonDirectory: String?, workTree: String?, detail: String, setting: String) -> Bool {
        guard let defaults = defaultsToUse() else { return true }
        let entry = hash(repository: commonDirectory ?? workTree ?? "-", detail: detail, setting: setting)
        return lock.withLock {
            var told = defaults.stringArray(forKey: defaultsKey) ?? []
            if told.contains(entry) { return false }
            told.append(entry)
            if told.count > capacity { told.removeFirst(told.count - capacity) }
            defaults.set(told, forKey: defaultsKey)
            return true
        }
    }

    private static func defaultsToUse() -> UserDefaults? {
        #if DEBUG
        if let injected = testDefaults { return injected.defaults }
        // A test host never touches the app's real defaults (`swift test` runs under `xctest` or `swiftpm-testing-helper`).
        let environment = ProcessInfo.processInfo.environment
        let processName = ProcessInfo.processInfo.processName
        if environment["XCTestConfigurationFilePath"] != nil || environment["XCTestBundlePath"] != nil
            || processName.hasSuffix("xctest") || processName.contains("swiftpm-testing-helper") { return nil }
        #endif
        return .standard
    }
}

// MARK: - Private state

private let hostGitLogger = Logger(subsystem: "com.nucleic", category: "hostgit")

private final class HostGitNoticeState: @unchecked Sendable {
    let lock = NSLock()
    var sink: (@Sendable (HostGitNotice) -> Void)?
    /// The sink that also takes the origin of the call (`install(originSink:)`); it wins over `sink`.
    var originSink: (@Sendable (HostGitNotice, HostGitCallOrigin) -> Void)?
    var noticeTimes: [String: Date] = [:]
    var logTimes: [String: Date] = [:]
    /// The keys of the once-only notice kinds (round 6d): admitted with no expiry, bounded like the others.
    var onceTimes: [String: Date] = [:]
}

private let hostGitNoticeState = HostGitNoticeState()

/// The level of a line, from its leading `hostgit.<name>` token (section 3.13's level column).
private enum HostGitLogLevel: String {
    case info, notice, error, fault

    static func of(_ line: String) -> HostGitLogLevel {
        let token = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).first.map(String.init) ?? ""
        switch token {
        case "hostgit.executable", "hostgit.lfs.push", "hostgit.mount.ok", "hostgit.userPrograms",
             "hostgit.capture.gated", "hostgit.index.staged", "hostgit.terminal.start":
            return .info
        // Round 6i (C-7, X-(d)): the carried patch's and the staged convert's lines, explicit rows.
        case "hostgit.carry.refused", "hostgit.carry.patch", "hostgit.carry.paths", "hostgit.convert.staged":
            return .notice
        case "hostgit.read.profile":
            return fields(of: line)["event"] == "fallback" ? .notice : .info
        case "hostgit.profile.after":
            let fields = fields(of: line)
            return fields["replay"] == "lost" || fields["head"] == "replaced" ? .notice : .info
        case "hostgit.location.refused", "hostgit.config.refused", "hostgit.transport.refused", "hostgit.lfs.missing",
             "hostgit.mount.refused", "hostgit.version.refused", "hostgit.index.refused":
            return .notice
        case "hostgit.location.changed", "hostgit.config.tamper":
            return .error
        case "hostgit.quarantine":
            return .fault
        default:
            // A line no row names: visible in the soak without being an error.
            return .notice
        }
    }

    private static func fields(of line: String) -> [String: String] {
        var result: [String: String] = [:]
        for word in line.split(separator: " ").dropFirst() {
            guard let equals = word.firstIndex(of: "=") else { continue }
            result[String(word[word.startIndex..<equals])] = String(word[word.index(after: equals)...])
        }
        return result
    }
}

/// The de-duplication of log lines and notices: a dictionary from key to last write, bounded at 256 keys (H3-D123).
private enum HostGitDedupe {
    static let capacity = 256

    /// True when `key` may be written now (and records it); false within `interval` of its last write. When the table is
    /// full, entries older than `interval` are dropped first, then the oldest. Round 6d: `interval` `.infinity` admits a
    /// key once while the table keeps it (the once-only notice kinds); a full table then drops its oldest key, which may
    /// show again (after 256 other such repositories).
    static func admit(
        key: String, now: Date, in table: inout [String: Date], interval: TimeInterval = HostGitNotices.dedupeInterval
    ) -> Bool {
        if let last = table[key], now.timeIntervalSince(last) < interval {
            return false
        }
        if table[key] == nil && table.count >= capacity {
            table = table.filter { now.timeIntervalSince($0.value) < interval }
            while table.count >= capacity, let oldest = table.min(by: { $0.value < $1.value }) {
                table.removeValue(forKey: oldest.key)
            }
        }
        table[key] = now
        return true
    }
}

// MARK: - The origin pin's texts (H3 landing 1b; M100 to M109, one source each)

extension HostGitNoticeTexts {
    /// A project name as the pin's texts show it: every control character a space, trimmed, at most 80 characters (then
    /// `…`); "this project" when nothing is left. The texts quote it in “ ”.
    static func pinProjectName(_ name: String) -> String {
        var cleaned = String.UnicodeScalarView()
        for scalar in name.unicodeScalars {
            let control = scalar.value < 0x20 || (0x7F...0x9F).contains(scalar.value)
                || scalar.value == 0x2028 || scalar.value == 0x2029
            cleaned.append(control ? Unicode.Scalar(UInt8(0x20)) : scalar)
        }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "this project" }
        let bounded = trimmed.count > 80 ? String(trimmed.prefix(80)) + "…" : trimmed
        return "\u{201C}\(bounded)\u{201D}"
    }

    /// `text` with every character Markdown reads as syntax escaped, so an address, a remote's name or a project name drawn
    /// as Markdown is never read as emphasis, code, a link, an image or an entity reference (`&sol;`): `\ ` * _ [ ] ( ) < > ! ~ &`. Only the markers
    /// `pinBoldHost` and the callers write themselves are Markdown; everything an agent can influence goes through here.
    static func pinMarkdownEscaped(_ text: String) -> String {
        var result = ""
        for character in text {
            if "\\`*_[]()<>!~&".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }

    /// `shown` (an address in its shown form) with its host in bold (`**host**`) as Markdown, everything escaped
    /// (`pinMarkdownEscaped`); the whole address, escaped, when the host cannot be found in it.
    static func pinBoldHost(in shown: String) -> String {
        guard let host = HostGitOriginPinRules.shownHost(shown),
              let range = shown.range(of: host, options: .caseInsensitive)
        else { return pinMarkdownEscaped(shown) }
        return pinMarkdownEscaped(String(shown[shown.startIndex..<range.lowerBound])) + "**"
            + pinMarkdownEscaped(String(shown[range])) + "**" + pinMarkdownEscaped(String(shown[range.upperBound...]))
    }

    /// M100, the sheet's title.
    static func pinSheetTitle(project: String) -> String {
        "Where does \(pinProjectName(project)) live?"
    }

    /// M100, the sheet's message.
    static let pinSheetMessage = "Nucleic pushes this project's work, fetches for it and opens its pull requests only at the "
        + "address you confirm here. Agents in this project can change its git settings, so check that this is the address "
        + "you expect."

    /// M100, the line under the message: the address the repository's own settings name (`address` as given; only its shown
    /// form is used), with the remote's name; or that they name none.
    /// The sheet builds it from the very address that is in its field (`OriginPinProposal.suggested`) and the remote that
    /// address came from, never from a separately chosen remote. An address that is not usable (a folder, a look-alike
    /// host) is "an address Nucleic can't use", never drawn.
    static func pinRepositoryNames(address: String?, remoteName: String?) -> String {
        guard let address else { return "The project's git settings name no address." }
        let name = remoteName.map { " (remote \(pinMarkdownEscaped($0)))" } ?? ""
        let shown = HostGitOriginPinRules.shownForm(address)
        guard shown != "this address" else {
            return "The project's git settings name an address Nucleic can't use\(name)."
        }
        return "The project's git settings name: \(pinBoldHost(in: shown))\(name)."
    }

    /// M100b: the user's own rewrite rules send the address elsewhere.
    static func pinUsersRewrite(host: String) -> String {
        "Your own git settings send this address to **\(pinMarkdownEscaped(host))**."
    }

    /// M100c: the checkbox for the `.lfsconfig` server: the whole address that will be stored (its shown form, no
    /// password), host in bold.
    static func pinLFSCheckbox(address: String) -> String {
        "Use the Git LFS server this project's .lfsconfig file names (\(pinBoldHost(in: HostGitOriginPinRules.shownForm(address)))) "
            + "for its large files"
    }

    /// M111: under the checkbox, when the file's `lfs.pushurl` names another server than its `lfs.url`. True whether the box is
    /// ticked or not: Nucleic never uses the file's upload server.
    static let pinLFSOtherUploadServer = "The repository also names a different Git LFS upload server. Nucleic never uses it."

    /// M112: the card's note, when `.lfsconfig` names a Git LFS address that can be offered and the pin stores none.
    static let pinLFSNotStored = "This project's .lfsconfig file names a Git LFS server, but no Git LFS address is stored here, "
        + "so large files go to the Git LFS server of the address above. Choose Change… to use the one the file names."

    /// M115: the card's and the sheet's note, when `.lfsconfig` names a Git LFS server that cannot be offered (a kind Nucleic
    /// can't use, or an address too long to be shown whole): no checkbox, and why. `reason` is the usual reason text.
    static func pinLFSCannotBeUsed(reason: String) -> String {
        "This project's .lfsconfig file names a Git LFS server that Nucleic can't use, so large files go to the Git LFS "
            + "server of the address above. \(reason)"
    }

    /// M116: the sheet's control for an LFS address the pin already stores when it is not the one the file offers: kept unless
    /// the user unticks it. `address` is the shown form, host in bold.
    static func pinLFSKeepStored(address: String) -> String {
        "Keep the Git LFS server stored for this project (\(pinBoldHost(in: HostGitOriginPinRules.shownForm(address))))"
    }

    /// The reason shown for a Git LFS address that is too long to be drawn whole (M115's reason).
    static let pinLFSTooLong = "Its address is too long to be shown here in full."

    /// M113: Publish to GitHub refuses for a project whose address is confirmed.
    static let pinPublishRefused = "This project already has a confirmed address, and Publish to GitHub would replace it. "
        + "To use another repository, choose Change… on the Remotes card in Project Settings."

    /// M101: what was not done for want of a pin. The banner, the chat's note and `lastError`.
    static func pinRequired(project: String, action: HostGitOriginPinRequired.Action) -> String {
        let what: String
        switch action {
        case .push: what = "push this chat's work"
        case .fetch: what = "fetch"
        case .pullRequest: what = "open the pull request"
        case .restore: what = "restore the chat's branch"
        case .tunnel: what = "set up the SSH tunnel"
        }
        return "Nucleic didn't \(what) for \(pinProjectName(project)): you haven't confirmed where this project lives yet. "
            + "Choose Confirm Address…, then try again."
    }

    /// M102: the repository's settings name another address than the pin.
    static func pinDiffers(remoteName: String, repositoryAddress: String, pinnedAddress: String) -> String {
        let pinnedHost = HostGitOriginPinRules.shownHost(pinnedAddress) ?? HostGitOriginPinRules.shownForm(pinnedAddress)
        // `remoteName` is `HostGitRepositoryRemote.name`: already shown (escaped, bounded, in curly quotation marks).
        return "The project's git settings name another address for \(pinMarkdownEscaped(remoteName)): "
            + "\(pinBoldHost(in: HostGitOriginPinRules.shownForm(repositoryAddress))). Nucleic keeps using "
            + "**\(pinMarkdownEscaped(pinnedHost))** until you change it here."
    }

    /// M103: a repository remote's row on the card.
    static let pinRepositoryRemoteRow = "In the project's git settings. Nucleic doesn't use it."

    /// M103b (Q3 a): the reason the card's edit controls and `AppStore`'s remote editing refuse in a project that has a pin.
    static let pinRemotesReadOnly = "This project's own git remotes are not used by Nucleic here, so Nucleic doesn't edit them. "
        + "Change them in Terminal with `git remote …`."

    /// M104 and M105: why the sheet's field cannot be used.
    static func pinProblem(_ problem: HostGitPinnedURLProblem, withoutPassword: String? = nil) -> String {
        switch problem {
        case .localPath, .fileScheme:
            return "Nucleic pushes and fetches only over https, ssh or http, not to a folder on this Mac."
        case .gitProtocol:
            return "Addresses that start with git: are unencrypted and unauthenticated. Use an https or ssh address."
        case .remoteHelper:
            return "Nucleic doesn't use git's remote helpers (addresses with \u{201C}::\u{201D})."
        case .carriesQueryOrFragment:
            return "Remove the part after \u{201C}?\u{201D} or \u{201C}#\u{201D}."
        case .carriesPassword:
            guard let withoutPassword else {
                return "This address includes a password or token. Nucleic doesn't keep passwords in its project settings: "
                    + "sign in through Managed Git or your git credential helper instead."
            }
            return "This address includes a password or token. Nucleic doesn't keep passwords in its project settings: it "
                + "will use \u{201C}\(HostGitOriginPinRules.shownForm(withoutPassword))\u{201D} and sign in through Managed Git "
                + "or your git credential helper."
        case .notPlainCharacters:
            // M110 (S5): the shown form of an address is plain ASCII, always.
            return "Write the host in its ASCII form (an \u{201C}xn--\u{201D} name) and use only plain characters in the address."
        case .hostNotPlain:
            // M114 (A4): a client decodes a `%` in the host, so the host as written is not the host that is contacted.
            return "Write the host plainly: letters, digits, dots and hyphens, with no \u{201C}%\u{201D} in it."
        case .empty, .startsWithDash, .controlCharacter, .unsupportedScheme:
            return pinCannotBeUsed
        }
    }

    /// The reason text for an address that cannot be used at all (M104's generic case). Also the reason shown for a Git LFS
    /// address that cannot be offered (M115).
    static let pinCannotBeUsed = "Nucleic can't use this kind of address. Use an https or ssh address."

    /// M106: the Remotes card's note (replaces M48 for a project the pin governs). True with and without an address, and
    /// about the Git LFS server that is used: the one of the pinned address, or the stored one when `.lfsconfig`'s was chosen.
    static func pinCardNote(hasPin: Bool, lfsServerStored: Bool) -> String {
        let only = hasPin ? "only at the address below" : "only at an address you confirm"
        var text = "Nucleic pushes, fetches and opens pull requests for this project \(only). Agents can change the "
            + "project's own git settings, so Nucleic doesn't use the addresses there; your global git settings (such as "
            + "insteadOf rules) still apply."
        if hasPin {
            text += lfsServerStored ? " Git LFS files go to the Git LFS server stored below."
                : " Git LFS files go to the Git LFS server of that address."
        }
        return text
    }

    /// M107: the requesting Mac's error when the sending device has no confirmed address for the project.
    static func pinCloneUnconfirmed(project: String, device: String) -> String {
        "\(pinProjectName(project)) can't be cloned onto this Mac: its address isn't confirmed on "
            + "\(HostGitRefusal.shownName(device, limit: 60)) yet. Confirm it there in the project's Remotes "
            + "settings, then try again."
    }

    /// M109: Publish to GitHub's note (Q3 a).
    static func pinPublishNote(address: String) -> String {
        "Nucleic didn't add this address to the repository's own git settings. For your own git in Terminal, run: "
            + "git remote add origin \(HostGitOriginPinRules.shownForm(address))"
    }
}

// MARK: - Confinement texts (round SB1: M117 and the interim M118)

extension HostGitNoticeTexts {
    /// M117 (round SB1; the owner's B-3 "the project is unavailable"): the operating-system protection the switch asks for
    /// cannot be applied to this project, so a call that would write is not run (never run without the protection, never
    /// retried without it); reads still run. `subject` is “<display name>” or "this repository" (the caller's, already
    /// escaped and bounded). Fixed phrases only: no path, no value, no git command, no terminal.
    static func confinementUnavailableText(_ reason: HostGitConfinementUnavailable, subject: String) -> String {
        let lead = "Nucleic didn't run git in \(subject). Nucleic runs git for sandboxed projects inside a macOS protection "
            + "that keeps git from changing anything outside the project, and "
        let tail = ", so Nucleic won't let git write there."
        let because: String
        let way: String
        switch reason {
        case .selfTestFailed:
            because = "that protection isn't working on this Mac right now"
            way = " Restarting Nucleic runs the check again."
        case .helperRefused:
            because = "the part of Nucleic that applies that protection didn't pass Nucleic's own checks"
            way = " Restarting Nucleic runs the check again."
        case .selfTestPending:
            because = "Nucleic is still checking that protection"
            way = " Try again in a moment."
        case .helperMissing:
            because = "the part of Nucleic that applies that protection is missing from this copy of Nucleic"
            way = " Installing Nucleic again puts it back."
        case .caseSensitiveVolume:
            because = "that protection can't tell apart names that differ only in upper- and lower-case letters, and the "
                + "disk holding this project does"
            way = " Moving the project to your Mac's own disk lets Nucleic work in it again."
        case .caseSensitivityUnknown:
            because = "Nucleic couldn't tell whether the disk holding this project treats upper- and lower-case letters "
                + "alike, which that protection needs to know"
            way = " Moving the project to your Mac's own disk lets Nucleic work in it again."
        case .tooManyRoots:
            because = "this project spans more folders than the protection can hold for one command"
            way = ""
        case .tooManyPaths:
            because = "this action needs more files than the protection can hold for one command"
            way = ""
        case .unresolvedPath:
            because = "a folder it needs couldn't be found or has a name the protection can't hold"
            way = ""
        case .argumentFileOutside:
            because = "a file this action needs lies where that protection can't reach it yet"
            way = ""
        case .scratchUnavailable:
            because = "Nucleic couldn't make a private work folder for it"
            way = " Restarting Nucleic tries again."
        case .locationOutsideRoots:
            because = "this project's folders aren't where Nucleic expects them"
            way = ""
        case .writeTargetMisplaced:
            because = "a file this action writes isn't in Nucleic's own data folder"
            way = ""
        }
        return lead + because + tail + way + " Change counts keep updating."
    }

    /// The operation named by a half-done marker, as a sentence part.
    private static func halfDoneOperation(_ marker: HostGitHalfDoneState.Marker) -> String {
        switch marker {
        case .mergeHead: return "merge"
        case .cherryPickHead: return "cherry-pick"
        case .revertHead: return "revert"
        case .rebaseMerge, .rebaseApply: return "rebase"
        case .sequencer: return "series of picks"
        }
    }

    /// M118, INTERIM wording (round SB1; the final wording belongs to round SB2, limit 196): the protection refused a write
    /// git believed was inside the project. The repository is stopped until Nucleic restarts. With markers, one sentence
    /// names the operation git left half done (a refused rebase, switch or fast-forward merge can leave none at all, with
    /// the files already at the target: the text says so only through "may"). `folder` is the notice's work tree (its last
    /// component is shown, escaped and bounded); nil shows a general phrase. `repositoryHash` decides the agent route.
    static func confinedRefusalText(
        markers: [HostGitHalfDoneState.Marker], subject: String, folder: String?, repositoryHash: String?
    ) -> String {
        let first = "Nucleic stopped git from writing outside \(subject) while it worked there: something in the project "
            + "points outside it, and an agent may have put it there. Nothing outside the project was changed, and "
            + "Nucleic won't run git in this project again until you restart Nucleic."
        var rest = "Ask the agent of one of this project's chats to remove what points outside the project."
        if !markers.isEmpty {
            var names: [String] = []
            for marker in markers {
                let name = halfDoneOperation(marker)
                if !names.contains(name) { names.append(name) }
            }
            let place = folder.map { HostGitRefusal.folderName(of: $0) } ?? "the project"
            let list = names.count == 1 ? "a \(names[0])" : "a " + names.dropLast().joined(separator: ", ") + " and a "
                + (names.last ?? "")
            rest += " Git stopped part-way through \(list), so \(place) may hold it half done: once that is removed, "
                + "ask the agent to finish or undo it."
        } else {
            rest += " Some of what git was doing may already be in the project's folder."
        }
        return HostGitRefusal.withAgentRoute(first + " " + rest, whatHappened: first, repositoryHash: repositoryHash)
    }
}

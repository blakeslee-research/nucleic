import Foundation
import Testing

@testable import NucleicCore

// Part C of slice H3 (hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md, sections 3.10, 3.13, 5.3 C; H3-D18, H3-D118,
// H3-D123): notices, redaction, the repository hash and the log function. The log and notice tests run inside
// `HostGitNotices.$testCapture` (DEBUG), with the capture's own clock and de-duplication state, so they neither sleep nor
// touch the installed sink. The suite reaches part C's own code only.

@Suite("Host git notices and log lines")
struct HostGitNoticesTests {
    @Test func repositoryHashIsStable() {
        // The first 8 hex digits of SHA-256 of the UTF-8 bytes of the string given.
        #expect(HostGitNotices.repositoryHash(commonDirectory: "/tmp/repo/.git") == "fbf971f8")
        #expect(HostGitNotices.repositoryHash(commonDirectory: "/Users/someone/code/project/.git") == "5d4970ce")
        let hash = HostGitNotices.repositoryHash(commonDirectory: "/nucleic-tests/missing/.git")
        #expect(hash == HostGitNotices.repositoryHash(commonDirectory: "/nucleic-tests/missing/.git"))
        #expect(hash.count == 8)
        #expect(hash.allSatisfy { "0123456789abcdef".contains($0) })
        // Pure: the string as given, never resolved on disk.
        #expect(HostGitNotices.repositoryHash(commonDirectory: "/tmp/repo/.git")
            != HostGitNotices.repositoryHash(commonDirectory: "/private/tmp/repo/.git"))
    }

    @Test func redactionHidesUrlSubsections() {
        let cases: [(String, String)] = [
            ("credential.https://example.invalid.helper", "credential.….helper"),
            ("credential.helper", "credential.helper"),
            ("url.git@example.invalid:.insteadof", "url.….insteadof"),
            ("http.https://example.invalid/.extraheader", "http.….extraheader"),
            ("lfs.https://example.invalid/info/lfs.access", "lfs.….access"),
            ("remote.origin.url", "remote.….url"),
            ("includeif.gitdir:~/work/.path", "includeif.….path"),
            ("Credential.https://example.invalid.Helper", "Credential.….Helper"),
            ("branch.feature/x.remote", "branch.….remote"),
            ("branch.someone@example.merge", "branch.….merge"),
            ("diff.a b.command", "diff.….command"),
            ("filter.crypt.clean", "filter.crypt.clean"),
            ("core.fsmonitor", "core.fsmonitor"),
            ("hook.pre-commit.command", "hook.pre-commit.command"),
        ]
        for (key, expected) in cases {
            #expect(HostGitNotices.redact(key: key) == expected, "\(key)")
        }
        let secret = HostGitNotices.redact(key: "http.https://VALUE-MARKER-1@example.invalid.extraheader")
        #expect(!secret.contains("VALUE-MARKER-1"))
    }

    #if DEBUG
    @Test func dedupesPerRepositoryKindAndKeys() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitNotices.post(notice(.locationRefused, "/nucleic-tests/a/.git"))
            HostGitNotices.post(notice(.locationRefused, "/nucleic-tests/a/.git"))
            #expect(capture.notices.count == 1)
            HostGitNotices.post(notice(.identityChanged, "/nucleic-tests/a/.git"))
            #expect(capture.notices.count == 2)
            HostGitNotices.post(notice(.locationRefused, "/nucleic-tests/b/.git"))
            #expect(capture.notices.count == 3)
            HostGitNotices.post(notice(.repositoryFilter, "/nucleic-tests/a/.git", keys: ["filter.a", "filter.b"]))
            #expect(capture.notices.count == 4)
            // The same key set in another order is the same notice.
            HostGitNotices.post(notice(.repositoryFilter, "/nucleic-tests/a/.git", keys: ["filter.b", "filter.a"]))
            #expect(capture.notices.count == 4)
            HostGitNotices.post(notice(.repositoryFilter, "/nucleic-tests/a/.git", keys: ["filter.c"]))
            #expect(capture.notices.count == 5)
            // Ten minutes later the first one is shown again.
            capture.advance(by: HostGitNotices.dedupeInterval)
            HostGitNotices.post(notice(.locationRefused, "/nucleic-tests/a/.git"))
            #expect(capture.notices.count == 6)
        }
        #expect(capture.lines.isEmpty)
    }

    @Test func logLineWrittenOncePerIntervalPerKey() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        let line = "hostgit.location.refused repo=0123abcd verb=status reason=link-below-root"
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitNotices.log(line, dedupeKey: "0123abcd|link-below-root")
            HostGitNotices.log(line, dedupeKey: "0123abcd|link-below-root")
            #expect(capture.lines.count == 1)
            capture.advance(by: HostGitNotices.dedupeInterval - 1)
            HostGitNotices.log(line, dedupeKey: "0123abcd|link-below-root")
            #expect(capture.lines.count == 1)
            capture.advance(by: 1)
            HostGitNotices.log(line, dedupeKey: "0123abcd|link-below-root")
            #expect(capture.lines.count == 2)
            // Another key is its own line.
            HostGitNotices.log("hostgit.location.refused repo=0123abcd verb=status reason=quarantined",
                               dedupeKey: "0123abcd|quarantined")
            #expect(capture.lines.count == 3)
        }
        #expect(capture.lines.map { $0.level } == ["notice", "notice", "notice"])
        #expect(capture.lines.first?.line == line)
    }

    @Test func logLineWithNilKeyAlwaysWritten() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        let line = "hostgit.quarantine repo=0123abcd cause=location"
        HostGitNotices.$testCapture.withValue(capture) {
            for _ in 0..<3 { HostGitNotices.log(line, dedupeKey: nil) }
        }
        #expect(capture.lines.count == 3)
        #expect(capture.lines.allSatisfy { $0.line == line && $0.level == "fault" })
        #expect(capture.dedupeKeyCount == 0)
    }

    @Test func logDedupeStateIsBounded() {
        // Full with nothing expired: the oldest key goes.
        let filling = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(filling) {
            for index in 0..<256 {
                HostGitNotices.log("hostgit.index.refused repo=k\(index) reason=size", dedupeKey: "k\(index)|size")
                filling.advance(by: 1)
            }
            #expect(filling.dedupeKeyCount == 256)
            HostGitNotices.log("hostgit.index.refused repo=new reason=size", dedupeKey: "new|size")
            #expect(filling.dedupeKeyCount == 256)
            #expect(filling.lines.count == 257)
            // `k0` was the oldest, so it was dropped and is written again; `k2` is still known.
            HostGitNotices.log("hostgit.index.refused repo=k0 reason=size", dedupeKey: "k0|size")
            #expect(filling.lines.count == 258)
            HostGitNotices.log("hostgit.index.refused repo=k2 reason=size", dedupeKey: "k2|size")
            #expect(filling.lines.count == 258)
            #expect(filling.dedupeKeyCount == 256)
        }

        // Full with every entry older than the interval: they all go first.
        let expiring = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(expiring) {
            for index in 0..<256 {
                HostGitNotices.log("hostgit.index.refused repo=k\(index) reason=size", dedupeKey: "k\(index)|size")
            }
            expiring.advance(by: HostGitNotices.dedupeInterval)
            HostGitNotices.log("hostgit.index.refused repo=fresh reason=size", dedupeKey: "fresh|size")
            #expect(expiring.dedupeKeyCount == 1)
        }

        // Many distinct keys never grow the state past 256.
        let many = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(many) {
            for index in 0..<1000 {
                HostGitNotices.log("hostgit.lfs.missing repo=k\(index) reason=missing", dedupeKey: "k\(index)|missing")
            }
        }
        #expect(many.lines.count == 1000)
        #expect(many.dedupeKeyCount == 256)
    }

    @Test func logLevelFollowsTheRow() {
        let capture = HostGitLogCapture()
        let lines: [(String, String)] = [
            ("hostgit.executable runner=app kind=apple version=2.39.5 ceiling=within hooks=none", "info"),
            ("hostgit.location.refused repo=0123abcd verb=status reason=quarantined", "notice"),
            ("hostgit.location.changed repo=0123abcd verb=commit what=worktree-identity", "error"),
            ("hostgit.quarantine repo=0123abcd cause=location", "fault"),
            ("hostgit.transport.refused repo=0123abcd verb=fetch reason=local-remote", "notice"),
            ("hostgit.lfs.push repo=0123abcd ok=true exit=0 profile=app-owned", "info"),
            ("hostgit.userPrograms repo=0123abcd helpers=1 ssh=default gpg=0 lfs=none truncated=false dropped=0", "info"),
            ("hostgit.read.profile repo=0123abcd event=built reason=- dropped=0", "info"),
            ("hostgit.read.profile repo=0123abcd event=fallback reason=unwritable-entry dropped=0", "notice"),
            ("hostgit.profile.after repo=0123abcd verb=push replayed=1 replay=ok fixedPointers=0 links=ok head=ok pruned=0",
             "info"),
            ("hostgit.profile.after repo=0123abcd verb=push replayed=0 replay=lost fixedPointers=0 links=ok head=ok pruned=0",
             "notice"),
            ("hostgit.profile.after repo=0123abcd verb=push replayed=0 replay=ok fixedPointers=0 links=ok head=replaced "
                + "pruned=0", "notice"),
            ("hostgit.index.refused repo=0123abcd reason=split-index", "notice"),
            ("hostgit.index.staged repo=0123abcd entries=3 bytes=10 ms=1 dropped=-", "info"),
            ("hostgit.mount.refused session=abc reason=nested-root", "notice"),
            ("hostgit.mount.ok session=abc roots=2", "info"),
        ]
        HostGitNotices.$testCapture.withValue(capture) {
            for (line, _) in lines { HostGitNotices.log(line, dedupeKey: nil) }
        }
        #expect(capture.lines.map { $0.level } == lines.map { $0.1 })
    }
    #endif
}

private func notice(_ kind: HostGitNotice.Kind, _ commonDirectory: String, keys: [String] = []) -> HostGitNotice {
    HostGitNotice(kind: kind, commonDirectory: commonDirectory, workTree: nil, redactedKeys: keys, verb: "status",
                  detail: nil)
}

private func notice(
    _ kind: HostGitNotice.Kind, _ commonDirectory: String?, verb: String, detail: String?, keys: [String] = []
) -> HostGitNotice {
    HostGitNotice(kind: kind, commonDirectory: commonDirectory, workTree: nil, redactedKeys: keys, verb: verb, detail: detail)
}

// Round 6d (`.orchestra-notes/h3-6d-w0.md`): the de-duplication key (delta review 9 S5-2), the once-only kinds (T8, T9,
// H2-3), and the banner and recovery texts this round adds or corrects (`HostGitNoticeTexts`, `HostGitRecoveryTexts`).
@Suite("Host git notices: round 6d")
struct HostGitNoticesRound6dTests {
    private let common = "/nucleic-tests/a/.git"
    private let demo = "\u{201C}Demo\u{201D}"

    // MARK: The key

    // The key holds the detail and the verb's text group, so one cause never hides another, and verbs that read the same
    // text share one key. Protects `noticeKey` and `Kind.textVerb`.
    @Test func noticeKeyDistinguishesCausesButNotVerbsThatReadAlike() {
        func key(_ kind: HostGitNotice.Kind, verb: String = "status", detail: String? = nil) -> String {
            HostGitNotices.noticeKey(notice(kind, common, verb: verb, detail: detail))
        }
        #expect(key(.locationRefused, detail: "link-below-root") != key(.locationRefused, detail: "reftable"))
        #expect(key(.locationRefused, verb: "status", detail: "reftable") == key(.locationRefused, verb: "diff", detail: "reftable"))
        #expect(key(.locationRefused, verb: "init") != key(.locationRefused, verb: "status"))
        #expect(key(.locationRefused, verb: "init") != key(.locationRefused, verb: "clone"))
        #expect(key(.profileUnavailable, detail: "busy") != key(.profileUnavailable, detail: "build-failed"))
        #expect(key(.partialClone, verb: "checkout") == key(.partialClone, verb: "switch"))
        #expect(key(.partialClone, verb: "checkout") != key(.partialClone, verb: "merge"))
        #expect(key(.stashGitlink, verb: "merge") == key(.stashGitlink, verb: "pull"))
        #expect(key(.stashGitlink, verb: "merge") != key(.stashGitlink, verb: "stash"))
        // A detail that is not a plain code never multiplies the keys.
        #expect(key(.locationRefused, detail: "/Users/x") == key(.locationRefused, detail: "/Users/y"))
        #expect(key(.locationRefused, detail: String(repeating: "x", count: 41))
            == key(.locationRefused, detail: String(repeating: "y", count: 41)))
        #expect(key(.locationRefused, detail: nil) == key(.locationRefused, detail: ""))
        // Exact forms (repository, kind, detail, verb group, keys; once-only kinds without detail and verb).
        #expect(key(.locationRefused, verb: "init", detail: "reftable")
            == "\(common)\u{1F}locationRefused\u{1F}reftable\u{1F}init\u{1F}")
        #expect(HostGitNotices.noticeKey(notice(.repositoryFilter, common, verb: "add", detail: "crypt", keys: ["b", "a"]))
            == "\(common)\u{1F}repositoryFilter\u{1F}crypt\u{1F}-\u{1F}a\u{1E}b")
        // Round 6e (review A1, S3-5): the once-only key holds the detail too, so one cause never hides another; the verb
        // still does not count.
        #expect(key(.hooksSkipped, verb: "push", detail: "global") == "once\u{1F}\(common)\u{1F}hooksSkipped\u{1F}global")
        #expect(key(.hooksSkipped, verb: "commit", detail: "global") == key(.hooksSkipped, verb: "push", detail: "global"))
        #expect(key(.hooksSkipped, verb: "commit", detail: "repository") != key(.hooksSkipped, verb: "push", detail: "global"))
        #expect(key(.signingSkipped, detail: "global-key") != key(.signingSkipped, detail: "unsigned"))
        #expect(key(.signingSkipped, detail: "/Users/x") == key(.signingSkipped, detail: "/Users/y"))
        #expect(HostGitNotices.noticeKey(notice(.globalConfigIgnored, "/nucleic-tests/b/.git", verb: "commit", detail: nil))
            == "once\u{1F}globalConfigIgnored")
    }

    @Test func kindPropertiesArePinned() {
        let once: Set<HostGitNotice.Kind> = [.hooksSkipped, .signingSkipped]
        for kind in HostGitNotice.Kind.allCases {
            let expected: HostGitNoticeRepetition = once.contains(kind)
                ? .oncePerRepository : (kind == .globalConfigIgnored ? .oncePerRun : .everyInterval)
            #expect(kind.repetition == expected, "\(kind)")
            #expect(kind.isLowPriority == (kind == .indexRecovered), "\(kind)")
        }
        #expect(HostGitNotice.Kind.allCases.count == 22)
        #expect(HostGitNotice.Kind.autostashPresent.textVerb("pull") == "merge")
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("cherry-pick") == "cherry-pick")
        #expect(HostGitNotice.Kind.operationInProgress.textVerb("--x") == "-")
        #expect(HostGitNotice.Kind.setupReplaced.textVerb("clone") == "clone")
        #expect(HostGitNotice.Kind.profileUnavailable.textVerb("commit") == "-")
        // Raw values posters and the banner match on.
        #expect(HostGitNotice.Kind.hooksSkipped.rawValue == "hooksSkipped")
        #expect(HostGitNotice.Kind.indexRecovered.rawValue == "indexRecovered")
    }

    #if DEBUG
    @Test func dedupeShowsEachCauseAndCollapsesVerbs() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(capture) {
            HostGitNotices.post(notice(.locationRefused, common, verb: "status", detail: "link-below-root"))
            HostGitNotices.post(notice(.locationRefused, common, verb: "diff", detail: "link-below-root"))
            #expect(capture.notices.count == 1)
            HostGitNotices.post(notice(.locationRefused, common, verb: "status", detail: "too-many-refs"))
            #expect(capture.notices.count == 2)
            HostGitNotices.post(notice(.locationRefused, common, verb: "init", detail: nil))
            #expect(capture.notices.count == 3)
            HostGitNotices.post(notice(.profileUnavailable, common, verb: "status", detail: "busy"))
            HostGitNotices.post(notice(.profileUnavailable, common, verb: "status", detail: "build-failed"))
            #expect(capture.notices.count == 5)
        }
    }

    // T8, T9: hooks and signing are told once per repository while the app runs, not every ten minutes; H2-3's ignored
    // global config once while the app runs. Protects `repetition` and the once table in `post`.
    @Test func onceKindsShowOncePerRepositoryOrPerRun() {
        let capture = HostGitLogCapture(now: { Date(timeIntervalSince1970: 1_000_000) })
        HostGitNotices.$testCapture.withValue(capture) {
            // Round 6e (review A1, S3-5): once per repository AND detail; the same detail with another verb is the same
            // cause (one banner), another detail is another cause (its own banner).
            HostGitNotices.post(notice(.hooksSkipped, common, verb: "commit", detail: "repository"))
            HostGitNotices.post(notice(.hooksSkipped, common, verb: "push", detail: "repository"))
            #expect(capture.notices.count == 1)
            HostGitNotices.post(notice(.hooksSkipped, common, verb: "push", detail: "global"))
            #expect(capture.notices.count == 2)
            capture.advance(by: HostGitNotices.dedupeInterval * 10)
            HostGitNotices.post(notice(.hooksSkipped, common, verb: "commit", detail: "repository"))
            #expect(capture.notices.count == 2)
            HostGitNotices.post(notice(.hooksSkipped, "/nucleic-tests/b/.git", verb: "commit", detail: nil))
            #expect(capture.notices.count == 3)
            HostGitNotices.post(notice(.signingSkipped, common, verb: "commit", detail: "unsigned"))
            #expect(capture.notices.count == 4)
            HostGitNotices.post(notice(.globalConfigIgnored, common, verb: "commit", detail: nil))
            HostGitNotices.post(notice(.globalConfigIgnored, "/nucleic-tests/b/.git", verb: "push", detail: nil))
            HostGitNotices.post(notice(.globalConfigIgnored, nil, verb: "commit", detail: nil))
            #expect(capture.notices.count == 5)
            capture.advance(by: HostGitNotices.dedupeInterval * 10)
            HostGitNotices.post(notice(.globalConfigIgnored, nil, verb: "commit", detail: nil))
            #expect(capture.notices.count == 5)
            // An every-interval kind still comes back after ten minutes.
            HostGitNotices.post(notice(.locationRefused, common, verb: "status", detail: "reftable"))
            capture.advance(by: HostGitNotices.dedupeInterval)
            HostGitNotices.post(notice(.locationRefused, common, verb: "status", detail: "reftable"))
            #expect(capture.notices.count == 7)
        }
    }
    #endif

    // MARK: Banner texts

    // Every location cause this round adds or corrects has its banner text, the refusal's text with the display name;
    // M3 proper (`pointer-mismatch`), the `init` and `clone` texts and an unknown or missing code keep the wording's own.
    // F3's sentence is added where M3's variant had it. Protects the routing in `HostGitNoticeTexts.text`.
    @Test func locationBannersByCause() {
        let tools = " OWN-TOOLS."
        for refusal in HostGitLocationRefusal.allCases {
            let text = HostGitNoticeTexts.text(
                notice(.locationRefused, common, verb: "status", detail: refusal.detailCode), subject: demo, ownTools: tools)
            if refusal == .pointerMismatch {
                #expect(text == nil)
                continue
            }
            let withTools = refusal == .linkBelowRoot || refusal == .gitEntryNotRegular
            #expect(text == refusal.text(subject: demo) + (withTools ? tools : ""), "\(refusal)")
        }
        #expect(HostGitNoticeTexts.text(notice(.locationRefused, common, verb: "status", detail: nil), subject: demo,
                                        ownTools: "") == nil)
        #expect(HostGitNoticeTexts.text(notice(.locationRefused, common, verb: "status", detail: "no-such-code"),
                                        subject: demo, ownTools: "") == nil)
        #expect(HostGitNoticeTexts.text(notice(.locationRefused, common, verb: "init", detail: "reftable"), subject: demo,
                                        ownTools: "") == nil)
        #expect(HostGitNoticeTexts.text(notice(.unsupportedLayout, common, verb: "status", detail: nil), subject: demo,
                                        ownTools: "")
            == "Nucleic didn't run git in \(demo): the project folder is a linked worktree or a submodule checkout, or lies "
                + "inside another repository, and Nucleic treats it as a folder agents can change (its sandbox is on, or "
                + "its settings were once saved with a sandbox setting). Nucleic can't check where its git settings come "
                + "from, so it doesn't run git in it. Add the main repository's own folder as the project instead.")
        #expect(HostGitNoticeTexts.text(notice(.locationRefused, common, verb: "status", detail: "reftable"),
                                        subject: demo, ownTools: "")
            == "Nucleic doesn't run git in \(demo) yet: it stores its refs in the reftable format, which this version of "
                + "Nucleic doesn't support in a repository agents can change. To use it with Nucleic now, ask the agent of "
                + "one of this project's chats to run this in its sandbox: `git refs migrate --ref-format=files` (it needs "
                + "git 2.46 or newer there). The agent runs it inside the project's sandbox, not with your rights, so the "
                + "repository's settings and hooks can't start programs on your Mac; what it changes in the repository "
                + "changes the project's folder on your Mac too. Support for reftable will return in a later version.")
            // round 6h (H3-D159): M15, the agent's route; round 6i (class T): M67
    }

    @Test func profileBannersCorrected() {
        func text(_ detail: String?, keys: [String] = []) -> String? {
            HostGitNoticeTexts.text(notice(.profileUnavailable, common, verb: "status", detail: detail, keys: keys),
                                    subject: demo, ownTools: "")
        }
        let opening = "Nucleic paused git in \(demo): it couldn't prepare the private copy of git settings it runs git "
            + "with, so it didn't run git there"
        // M26 (T5).
        // Round 6g (RC6f-8): no number of seconds.
        #expect(text("busy") == opening + " (another git call of Nucleic was working in this repository (in this copy of "
            + "Nucleic or in another one, such as a release, canary or development build) and didn't finish while Nucleic "
            + "waited for it). Change counts, commits and new chats for this project wait until it has finished; try again "
            + "then.")
        // M11 `buildFailed` (T5).
        #expect(text("build-failed") == opening + " (the copy couldn't be written or checked; the disk may be full, or the "
            + "repository's git folder changed while Nucleic was reading it). Nucleic tries again on the next git call; if "
            + "this keeps happening, check that the disk has free space.")
        // T6: named from the keys when the poster passes `extensions.<name>`.
        #expect(text("unknown-extension", keys: ["extensions.worktreeconfig"])
            == "Nucleic paused git in \(demo): it uses the git extension `worktreeconfig`, which this version of Nucleic "
                + "doesn't support, so Nucleic runs no git in this project until an update supports it. Your own git is "
                + "unaffected.")
        #expect(text("unknown-extension", keys: ["credential.https://h.example.helper", "extensions.a/b"])
            == "Nucleic paused git in \(demo): it uses a git extension that this version of Nucleic doesn't support, so "
                + "Nucleic runs no git in this project until an update supports it. Your own git is unaffected.")
        // M27 (T4), under both kinds a poster may use.
        let m27 = HostGitRefusal.usersExcludesInsideRootText(subject: demo)
        #expect(text("users-excludes-inside") == m27)
        #expect(HostGitNoticeTexts.text(notice(.excludesOutside, common, verb: "commit", detail: "users-excludes-inside"),
                                        subject: demo, ownTools: "") == m27)
        #expect(m27.contains("This stops commits in every project."))
        // Unchanged reasons and M11b keep the wording's own text.
        for unchanged in [nil, "data-root", "unreadable-config", "unwritable-entry", "too-many-filters", "excludes-outside",
                          "no-such-code"] {
            #expect(text(unchanged) == nil, "\(unchanged ?? "nil")")
        }
        #expect(HostGitNoticeTexts.text(notice(.excludesOutside, common, verb: "commit", detail: nil), subject: demo,
                                        ownTools: "") == nil)
    }

    @Test func newBannerTextsArePinned() {
        func text(_ kind: HostGitNotice.Kind, verb: String = "commit", detail: String? = nil) -> String? {
            HostGitNoticeTexts.text(notice(kind, common, verb: verb, detail: detail), subject: demo, ownTools: "")
        }
        // M18 (T8). Round 6e (review A2, A2-8): neutral about what was done (it is posted when a profile is built, a
        // status refresh included), the same for every verb.
        let hooksRepository = "Nucleic's own git does not run the git hooks of \(demo) (for example pre-commit or "
            + "pre-push checks) when it commits or pushes there. Agents can change hooks and the files they read, so "
            + "Nucleic never runs them. Your own git still runs them; CI should too."
        let hooksGlobal = "Nucleic's own git does not run the git hooks your global `core.hooksPath` names (for example "
            + "pre-commit or pre-push checks) when it commits or pushes in \(demo). Hooks run programs on files agents can "
            + "change, so Nucleic never runs them. Your own git still runs them; CI should too."
        #expect(text(.hooksSkipped, detail: "repository") == hooksRepository)
        #expect(text(.hooksSkipped, verb: "push", detail: "repository") == hooksRepository)
        #expect(text(.hooksSkipped, verb: "push", detail: "global") == hooksGlobal)
        #expect(text(.hooksSkipped, verb: "commit", detail: "global") == hooksGlobal)
        #expect(text(.hooksSkipped, verb: "status", detail: nil) == hooksRepository)
        #expect(!hooksRepository.contains("committed") && !hooksGlobal.contains("pushed"))
        // M19 (T9).
        // Round 6e (review A1, S1-1): unsigned only when the commit would fail under the user's global settings, which
        // every unsigned text now says; `no-key` and `no-program` for a repository that names no key or program.
        #expect(text(.signingSkipped, detail: "unsigned")
            == "Nucleic made its commit in \(demo) unsigned: your global git config turns signing on but gives git no key "
                + "or program it can sign with here, and this repository's own git config names a signing key or signing "
                + "program, which Nucleic doesn't use in a project agents can change. To have Nucleic sign there, set it "
                + "in your global git config, for example in an `[includeIf \"gitdir:\u{2026}\"]` section for this folder.")
        #expect(text(.signingSkipped, detail: "no-key")
            == "Nucleic made its commit in \(demo) unsigned: your global git config turns signing on with the ssh format "
                + "but names no key (`user.signingKey`) and no `gpg.ssh.defaultKeyCommand`, so git couldn't have signed "
                + "it. To have Nucleic sign there, set one of them in your global git config.")
        #expect(text(.signingSkipped, detail: "no-program")
            == "Nucleic made its commit in \(demo) unsigned: your global git config turns signing on, but Nucleic found no "
                + "signing program for its format (`gpg`, `gpgsm` or `ssh-keygen`) outside the folders agents can change, "
                + "so git couldn't have signed it. To have Nucleic sign there, install the program or name it in your "
                + "global git config (`gpg.program`, `gpg.x509.program` or `gpg.ssh.program`).")
        #expect(text(.signingSkipped, detail: "global-key")
            == "Nucleic signed its commit in \(demo) with the key from your global git config, not the one this "
                + "repository's own git config names: Nucleic doesn't use a repository's own signing settings in a project "
                + "agents can change. To sign with that key, set it in your global git config, for example in an "
                + "`[includeIf \"gitdir:\u{2026}\"]` section for this folder.")
        // M20 (H2-3; round 6h, RA-2: no advice to link to a file agents could have changed).
        #expect(text(.globalConfigIgnored)
            == "Nucleic doesn't read your global git config: it is reached through a link into \(demo), a folder agents "
                + "can change. Until your global git config is a file outside every folder agents work in, Nucleic's git "
                + "runs without your name, email and other global settings, so its commits may carry no name or the wrong "
                + "one. Agents could have changed that file while it was there: check its content before you use it "
                + "again.")
        // M32. Round 6g (H3-D142): no `git status` (it runs the filters the repository names).
        #expect(text(.indexRecovered, detail: "completed")
            == "Nucleic finished an interrupted update of the git index of \(demo).")
        #expect(text(.indexRecovered, detail: "rolled-back")
            == "Nucleic undid an interrupted update of the git index of \(demo), so the index is as it was before that "
                + "update; check the changes Nucleic lists there before you commit.")
        #expect(text(.indexRecovered, detail: "x")
            == "Nucleic repaired an interrupted update of the git index of \(demo); check the changes Nucleic lists there "
                + "before you commit.")
        // M16, M17, M28, M29, M31: the refusal's text with the display name.
        #expect(text(.autostashPresent, verb: "merge") == HostGitRefusal.autostashText(verb: "merge", subject: demo))
        #expect(text(.operationInProgress, verb: "cherry-pick", detail: "ship")
            == HostGitRefusal.operationInProgressText(.cherryPick, occasion: .ship, subject: demo))
        #expect(text(.gitProtocolRemote, verb: "fetch", detail: "origin")
            == "Nucleic doesn't fetch from or push to the remote \u{201C}origin\u{201D}: its URL starts with `git:`, git's "
                + "own protocol, which is unencrypted and unauthenticated. Use an https or ssh address for it in the "
                + "project's Remotes settings.")   // round 6h (H3-D159): M28, the safe alternative only
        #expect(text(.linkedFolder, detail: "worktree") == HostGitRefusal.linkedFolderText(.worktree, subject: demo))
        #expect(text(.linkedFolder, detail: "worktree")?.contains("the folder where \(demo) keeps its worktrees") == true)
        #expect(text(.setupReplaced, verb: "clone") == HostGitRefusal.setupDestinationReplacedText(.clone))
        // M14 and M14b (R6-5).
        #expect(text(.stashGitlink, verb: "stash") == HostGitRefusal.stashWithGitlinkText(subject: demo))
        #expect(text(.stashGitlink, verb: "merge") == HostGitRefusal.mergeWithGitlinkText(subject: demo))
        #expect(text(.mergeGitlink, verb: "merge") == HostGitRefusal.mergeWithGitlinkText(subject: demo))
        // Kinds whose banner this round does not change.
        for kind: HostGitNotice.Kind in [.configRefused, .localRemote, .identityChanged, .lfsMissing, .indexRefused,
                                         .repositoryFilter, .partialClone] {
            #expect(text(kind) == nil, "\(kind)")
        }
    }

    // Every kind this round adds, with every detail and verb a poster may pass and hostile ones, named project or not, has a
    // sentence: long enough, ending in a full stop, without a path, hash, URL or host. Protects `HostGitNoticeTexts.text`.
    @Test func everyNewKindHasAPlainText() {
        let kinds: [HostGitNotice.Kind] = [
            .autostashPresent, .operationInProgress, .hooksSkipped, .signingSkipped, .globalConfigIgnored,
            .gitProtocolRemote, .linkedFolder, .setupReplaced, .indexRecovered,
        ]
        let details: [String?] = [
            nil, "", "repository", "global", "unsigned", "global-key", "completed", "rolled-back", "turn-end", "ship",
            "promote", "snapshot", "worktree", "chat-start", "origin", "/Users/someone/.ssh/id_ed25519",
            "git://h.example/r.git", "-n", String(repeating: "x", count: 41),
        ]
        let verbs = ["-", "commit", "push", "merge", "pull", "rebase", "init", "clone", "cherry-pick", "revert", "--x"]
        let hash = HostGitNotices.repositoryHash(commonDirectory: common)
        for kind in kinds {
            for detail in details {
                for verb in verbs {
                    for subject in [demo, "this repository"] {
                        let given = HostGitNotice(
                            kind: kind, commonDirectory: common, workTree: "/Users/someone/code/p",
                            redactedKeys: ["credential.https://h.example.helper"], verb: verb, detail: detail)
                        guard let text = HostGitNoticeTexts.text(given, subject: subject, ownTools: "") else {
                            Issue.record("no text for \(kind)")
                            continue
                        }
                        #expect(text.count > 40)
                        #expect(text.last == ".")
                        // No path may appear. Round 6h (H3-D159): every backticked span right after the agent lead
                        // is removed first.
                        #expect(!HostGitTypesTests.withoutAgentCommandSpans(text).contains("/"))
                        #expect(!text.contains(hash))
                        #expect(!text.contains("someone"))
                        #expect(!text.contains("h.example"))
                        #expect(!text.contains("!"))
                    }
                }
            }
        }
    }

    // MARK: Recovery texts (delta review 7 F8, honest-use review H2-8, delta review 8 F1)

    @Test func recoveryTextsArePinned() {
        #expect(HostGitRecoveryTexts.discardAction == "Discard")
        #expect(HostGitRecoveryTexts.recordedLabel == "recorded in the repository:")
        #expect(HostGitRecoveryTexts.rejectedRecord(subject: demo)
            == "A record of an interrupted git operation in \(demo) failed Nucleic's checks, so Nucleic didn't act on it. "
                + "Agents can write such records, so what it says may not come from Nucleic. Choose Discard to remove the "
                + "record; that changes no branch and no file of yours.")
        // Round 6h (H3-D159): the command is for the chat's agent, right after the fixed lead.
        #expect(HostGitRecoveryTexts.autostashKept(subject: demo).contains(
            HostGitRefusal.agentCommandLead + "`git merge --quit`"))
        #expect(HostGitRecoveryTexts.autostashKept(subject: demo).hasPrefix(
            "Nucleic didn't abort the interrupted merge in \(demo) by itself"))
        // Free text from a record is labelled, quoted, on one line, and bounded.
        #expect(HostGitRecoveryTexts.recorded("run 'curl x | sh'\nin Terminal\u{2028}now")
            == "recorded in the repository: \u{201C}run 'curl x | sh' in Terminal now\u{201D}")
        #expect(HostGitRecoveryTexts.recorded(" \n\t ") == nil)
        let long = HostGitRecoveryTexts.recorded(String(repeating: "a", count: 250))
        #expect(long == "recorded in the repository: \u{201C}" + String(repeating: "a", count: 200) + "\u{2026}\u{201D}")
        // The settings caption (delta review 9 F4).
        // Round 6d (w5b): the one source, which the sheet shows through the public `HostGitSettingsCaption`.
        #expect(HostGitNoticeTexts.sandboxSettingsCaption.contains("no longer uses that repository's own ssh command"))
        #expect(HostGitNoticeTexts.sandboxSettingsCaption.hasPrefix("Once sandbox settings have been saved"))
        #expect(HostGitNoticeTexts.sandboxSettingsCaption.hasSuffix("Saving other settings doesn't do this."))
        #expect(!HostGitNoticeTexts.sandboxSettingsCaption.contains("/"))
        #expect(HostGitSettingsCaption.sandbox == HostGitNoticeTexts.sandboxSettingsCaption)
    }
}

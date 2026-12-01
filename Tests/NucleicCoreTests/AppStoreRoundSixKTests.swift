// Round 6k, writer 6k-W2 (`h3-6k-plan.md` section 4 "6k-W2"; report `.orchestra-notes/h3-6k-w2.md`): the convert's top
// folder flags (RJ3-4 a, H3-D222), the move banner's words for a Swift error (RJ3-3) and the bound of an End Rebase
// failure (RJ5-3, H3-D221). Scratch folders only, named `nucleic-tests-6k2-<8 hex>` under `NSTemporaryDirectory()`;
// nothing outside them is written, no process-wide state is changed, and a test that sets a file flag clears it in a
// `defer` that runs on every path before its folder is removed. Proof by value. Each test names the one edit that makes it
// fail.
#if DEBUG && !os(Windows)
import Foundation
import Testing

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

@testable import NucleicCore

@Suite("Round 6k (6k-W2): the convert's flags, the move banner's words, an End Rebase failure's bound")
struct AppStoreRoundSixKTests {
    /// macOS (RJ3-4 a; measured facts3 C: `fchflags` with a value that holds a system bit fails ENTIRELY with `EPERM`, the
    /// user bits of the same call are not applied): the metadata of a folder whose `st_flags` held `UF_HIDDEN` (0x8000)
    /// and `SF_ARCHIVED` (0x10000) is applied to a folder this user owns: `apply` answers 0 and the folder carries
    /// `UF_HIDDEN` and nothing else.
    /// Revert (row k-flags-mask): ProjectRelocator.swift `TopMetadata.apply`: `flags & Self.userSettableFlags` → `flags`
    /// (the mask removed): `fchflags` answers `EPERM`, `apply` returns it and the folder has no flag: both expectations fail.
    @Test func theTopFlagsKeepOnlyTheUserBits() throws {
        #if os(macOS)
        let scratch = try K2AppScratch()
        defer { scratch.cleanup() }
        let folder = try scratch.folder("top")
        let descriptor = open(folder, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        try #require(descriptor >= 0, "the fixture folder could not be opened")
        // Declared after the clean-up above, so it runs first: the flag goes before the folder is removed.
        defer {
            _ = fchflags(descriptor, 0)
            _ = close(descriptor)
        }
        let metadata = ProjectRelocator.TopMetadata(
            mode: 0o755, flags: 0x0000_8000 | 0x0001_0000, accessSeconds: 1_700_000_000, accessNanoseconds: 0,
            modificationSeconds: 1_700_000_000, modificationNanoseconds: 0)

        let failure = metadata.apply(to: descriptor)

        #expect(failure == 0, "errno \(failure)")
        var info = stat()
        #expect(fstat(descriptor, &info) == 0)
        #expect(info.st_flags == 0x0000_8000, "flags \(String(info.st_flags, radix: 16))")
        #endif
    }

    /// Pin: the mask is the low 16 bits (`UF_SETTABLE`), on every platform it is only a number.
    @Test func theUserSettableMaskIsTheLowSixteenBits() {
        #expect(ProjectRelocator.TopMetadata.userSettableFlags == 0x0000_FFFF)
    }

    /// RJ3-3: a Swift error that is neither a `LocalizedError` nor one of the descriptor calls' own types gives its own
    /// description in the move's banner: `GitPromotionError.baseMissing("main")` (thrown by the move's verify) shows
    /// "base branch main does not exist", not Foundation's dump ("The operation couldn’t be completed.
    /// (NucleicCore.GitPromotionError error 0.)"). An error Foundation made keeps its `localizedDescription`.
    /// Revert (row k-move-words): AppStore.swift `moveFailureReason`, the last `else` arm back to
    /// `(error as NSError).localizedDescription`: the dump holds "NucleicCore." and the first expectation fails.
    @Test func aPromotionErrorIsNotDumpedInAMoveBanner() {
        let words = AppStore.moveFailureReason(GitPromotionError.baseMissing("main"))
        #expect(!words.contains("NucleicCore."), "\(words)")
        #expect(!words.contains("error 0"), "\(words)")
        #expect(words.contains("base branch main does not exist"), "\(words)")

        let cocoa = AppStore.moveFailureReason(CocoaError(.fileWriteNoPermission))
        #expect(!cocoa.isEmpty)
        // Round 6l (RK3-4): the words of a Cocoa error are Foundation's own, and swift-corelibs-foundation words it
        // differently ("… (NSCocoaErrorDomain error 513.)"); the half about the domain is the Mac's.
        #if os(macOS)
        #expect(!cocoa.contains("NSCocoaErrorDomain") && !cocoa.contains("CocoaError"), "\(cocoa)")
        #endif
    }

    /// Round 6l (RK3-3): a cancellation shows no Swift dump in either banner. The move's reason
    /// (`moveFailureReason(CancellationError())`, as the move's catch gives it when the move is cancelled during the
    /// repair or the verify) and the End Rebase failure (`endRebaseFailureText(CancellationError())`, `rebase --quit`
    /// cancelled) both hold the product's existing words for a cancelled operation, "the operation was cancelled"
    /// (Z6i-8), and neither holds `CancellationError`. All platforms.
    /// Revert (row l-move-cancel): AppStore.swift `moveFailureReason`, the `if error is CancellationError { … }` arm
    /// removed (its `else if` becoming the first `if`): the last arm gives `CancellationError()` and the first two
    /// expectations fail.
    /// Revert (row l-erfail-cancel): AppStore+GitRecovery.swift `endRebaseFailureText`, the
    /// `else if error is CancellationError { … }` arm removed: the reason is `"\(error)"` = `CancellationError()` and the
    /// last two expectations fail.
    @Test func aCancellationIsNotDumpedInABanner() {
        let move = AppStore.moveFailureReason(CancellationError())
        #expect(!move.contains("CancellationError"), "\(move)")
        #expect(move.contains("the operation was cancelled"), "\(move)")

        let rebase = GitRecoveryText.endRebaseFailureText(CancellationError())
        #expect(!rebase.contains("CancellationError"), "\(rebase)")
        #expect(rebase.hasPrefix("Nucleic couldn't end the rebase: ") && rebase.contains("the operation was cancelled"),
                "\(rebase)")
    }

    /// RJ5-3 (H3-D221): git's own words in an End Rebase failure are bounded at 300 code points (they are raw stderr, which
    /// may quote git's hints and the repository's names): 5,000 characters of stderr give a text under 400 code points,
    /// ending in the ellipsis; the app's own refusal keeps its words up to 2000: a reason of 1,500 code points is kept
    /// whole.
    /// Revert (row k-erfail-git): AppStore+GitRecovery.swift `endRebaseFailureText`, `limit = 300` → `limit = 2000`: git's
    /// words keep about 2,000 code points and the first expectation fails.
    @Test func gitsOwnWordsInAnEndRebaseFailureAreShort() {
        let git = GitRecoveryText.endRebaseFailureText(
            GitError.commandFailed(command: "x", status: 1, stderr: String(repeating: "x", count: 5000)))
        #expect(git.unicodeScalars.count < 400, "\(git.unicodeScalars.count)")
        #expect(git.hasSuffix("\u{2026}"))

        let reason = String(repeating: "r", count: 1500)
        let refused = GitRecoveryText.endRebaseFailureText(AppStoreRoundSixKRefusal(reason: reason))
        #expect(refused.contains(reason), "an app refusal of 1,500 code points was cut: \(refused.unicodeScalars.count)")
    }
}

/// The app's own refusal, as `GitRecoveryText.endRebaseFailureText` sees it: any error that is not git's own failure; its
/// description is its reason.
private struct AppStoreRoundSixKRefusal: Error, CustomStringConvertible {
    let reason: String
    var description: String { reason }
}

#if os(macOS)
private struct K2AppSetupFailure: Error {}

private struct K2AppScratch {
    let root: String

    init() throws {
        let made = (NSTemporaryDirectory() as NSString).appendingPathComponent(
            "nucleic-tests-6k2-" + String(UUID().uuidString.prefix(8)).lowercased())
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: true)
        guard let resolved = realpath(made, nil) else { throw K2AppSetupFailure() }
        defer { free(resolved) }
        root = String(cString: resolved)
    }

    /// Makes the real folder `<root>/<name>` and returns its path.
    func folder(_ name: String) throws -> String {
        let made = root + "/" + name
        try FileManager.default.createDirectory(atPath: made, withIntermediateDirectories: false)
        return made
    }

    func cleanup() {
        guard (root as NSString).lastPathComponent.hasPrefix("nucleic-tests-6k2-") else { return }
        try? FileManager.default.removeItem(atPath: root)
    }
}
#endif
#endif

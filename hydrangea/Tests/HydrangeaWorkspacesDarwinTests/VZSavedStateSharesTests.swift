// A saved machine is restored with the share list recorded in its manifest, not the list of the spec
// the caller passed for this boot. The engine therefore throws the saved state away when the two lists
// differ, and never restores after a mismatch, even when throwing it away failed. The decision is a pure
// function plus its order in `performBoot`, so it is tested without starting a machine.
#if os(macOS)
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesDarwin

@Suite("Saved VM state and the share list")
struct VZSavedStateSharesTests {
    /// The SDK initialiser has no defaults for the idle timeout and the account (the app's defaulted
    /// extension is not visible here), so both are passed.
    private func spec(
        _ mounts: [MacVMSpec.Mount], os: WorkspaceGuestOS = .macOS, cpus: Int = 4, memoryGiB: Int = 8
    ) -> MacVMSpec {
        MacVMSpec(
            name: "chat-1", os: os, cpus: cpus, memoryGiB: memoryGiB, mounts: mounts, idleTimeout: 600,
            sshUser: "agent")
    }

    private func manifest(
        _ mounts: [MacVMSpec.Mount], os: WorkspaceGuestOS = .macOS, cpus: Int = 4, memoryGiB: Int = 8
    ) -> MacVMSavedStateManifest {
        MacVMSavedStateManifest(bootSpec: spec(mounts, os: os, cpus: cpus, memoryGiB: memoryGiB))
    }

    // Made-up paths: no folder of a real user.
    private let root = MacVMSpec.Mount(host: "/vm-shares-tests/project", name: "project", readOnly: false)
    private let base = MacVMSpec.Mount(host: "/vm-shares-tests/project-wt", name: "wt", readOnly: false)
    private let worktree = MacVMSpec.Mount(
        host: "/vm-shares-tests/project-wt/chat-1", name: "chat-1", readOnly: false)

    @Test("the same shares restore")
    func sameSharesRestore() {
        #expect(VZWorkspaceEngine.savedStateSharesMatch(manifest([root, base]), spec: spec([root, base])))
        #expect(VZWorkspaceEngine.savedStateSharesMatch(manifest([]), spec: spec([])))
    }

    @Test("a machine saved with the worktree on its own does not restore into the root and base list")
    func oldWorktreeShareIsDiscarded() {
        // The case this guards: saved before the share list changed, the manifest still names the
        // chat's own worktree, which the fresh check no longer allows.
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([worktree]), spec: spec([root, base])))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root, base, worktree]), spec: spec([root, base])))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root]), spec: spec([root, base])))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root, base]), spec: spec([])))
    }

    @Test("every field that decides which directory is opened, and how, counts")
    func everyFieldCounts() {
        let saved = manifest([root])
        let readOnly = MacVMSpec.Mount(host: root.host, name: root.name, readOnly: true)
        let renamed = MacVMSpec.Mount(host: root.host, name: "other", readOnly: false)
        let automount = MacVMSpec.Mount(
            host: root.host, name: root.name, readOnly: false, recreateHostPath: false)
        let mountPoint = MacVMSpec.Mount(
            host: root.host, name: root.name, readOnly: false, guestPath: "/mnt/x")
        for changed in [readOnly, renamed, automount, mountPoint] {
            #expect(!VZWorkspaceEngine.savedStateSharesMatch(saved, spec: spec([changed])))
        }
    }

    @Test("only the shares are compared: other hardware in the manifest does not prevent a restore")
    func otherHardwareStillMatches() {
        // The restore rebuilds the saved CPUs, memory and guest OS on purpose (`restoring`), so a
        // Settings change made while the guest was suspended keeps its state; the shares alone decide.
        let saved = manifest([root, base], os: .linux, cpus: 2, memoryGiB: 4)
        #expect(VZWorkspaceEngine.savedStateSharesMatch(saved, spec: spec([root, base], cpus: 6, memoryGiB: 12)))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(saved, spec: spec([root], cpus: 2, memoryGiB: 4)))
    }

    @Test("another spelling of the same directory is a difference")
    func spellingIsADifference() {
        for spelled in [
            "/vm-shares-tests/project/", "/vm-shares-tests/./project", "/vm-shares-tests//project",
            "/vm-shares-tests/Project", "/private/vm-shares-tests/project", "/vm-shares-tests/project/../project",
        ] {
            let other = MacVMSpec.Mount(host: spelled, name: root.name, readOnly: false)
            #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root]), spec: spec([other])))
        }
    }

    @Test("the order of the list does not matter, a repeated entry does")
    func orderDoesNotMatter() {
        #expect(VZWorkspaceEngine.savedStateSharesMatch(manifest([root, base]), spec: spec([base, root])))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root, root]), spec: spec([root])))
        #expect(!VZWorkspaceEngine.savedStateSharesMatch(manifest([root]), spec: spec([root, root])))
    }

    @Test("a save without a manifest restores with the caller's own spec, so there is nothing to compare")
    func noManifestRestoresWithTheCallersSpec() {
        #expect(VZWorkspaceEngine.savedStateSharesMatch(nil, spec: spec([root, base])))
        // `restoring` is what the engine does with a manifest: it takes the saved shares, which is why
        // a mismatch has to be caught before it.
        let restored = manifest([worktree]).restoring(spec([root, base]))
        #expect(restored.mounts == [worktree])
    }

    /// Source pin (the boot needs a machine): in `performBoot` the comparison is computed once into
    /// `sharesMatch`, a mismatch discards the save and logs a delete that left the file behind, and
    /// the restore branch is entered only under `if sharesMatch, ...`, so a failed delete can never
    /// lead to restoring a mismatched share list (finding S3 of h3-delta-review-3). A unit test cannot
    /// make the delete fail, hence the pin.
    @Test("performBoot restores only when the shares matched, whether or not the discard worked")
    func performBootRestoresOnlyWhenTheSharesMatched() throws {
        let file = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/HydrangeaWorkspacesDarwin/VM/VZWorkspaceEngine.swift")
        let source = try String(contentsOf: file, encoding: .utf8)
        let start = try #require(source.range(of: "private func performBoot("))
        let rest = source[start.upperBound...]
        let end = try #require(rest.range(of: "\n    }\n"))
        let body = String(rest[..<end.lowerBound])
        let code = body.components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }

        func index(_ text: String) -> Int? { code.firstIndex { $0.contains(text) } }
        let ask = index("let sharesMatch = Self.savedStateSharesMatch(manifest, spec: spec)")
        let mismatch = index(", !sharesMatch {")
        let discard = index("Self.discardSavedState(in: bundle)")
        let failedDelete = index("failed: the file is still there")
        let guarded = index("if sharesMatch, FileManager.default.fileExists(atPath: bundle.savedStateURL.path) {")
        let restore = index("manifest.map { $0.restoring(spec) }")
        #expect(ask != nil && mismatch != nil && discard != nil && failedDelete != nil && guarded != nil && restore != nil)
        if let ask, let mismatch, let discard, let failedDelete, let guarded, let restore {
            #expect(ask < mismatch && mismatch < discard && discard < failedDelete)
            #expect(failedDelete < guarded && guarded < restore)
        }
        // One comparison, and no restore branch guarded by the file's existence alone.
        #expect(code.filter { $0.contains("savedStateSharesMatch(") }.count == 1)
        let existenceGuards = code.filter {
            $0.contains("if ") && $0.contains("fileExists(atPath: bundle.savedStateURL.path) {")
        }
        #expect(existenceGuards.allSatisfy { $0.contains("sharesMatch") }, "a restore is guarded by existence alone")
    }
}
#endif

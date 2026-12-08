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

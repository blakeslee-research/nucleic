import Foundation
import Testing

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Covers the script that ships Managed Git's key material into a guest VM. The install itself needs a
/// booted guest, but the script it dispatches is pure and is where the interesting failure modes live:
/// wrong permissions on a private key (OpenSSH refuses it outright), a heredoc that eats the rest of
/// the script, or a stale key surviving into a re-provision.
@Suite("Mac VM managed git install script")
struct MacVMGitCredentialsTests {

    /// Hand `files` over as the base-image host port does, run `installScript` over them, hand back
    /// the script.
    private func script(
        _ files: [String: (contents: String, executable: Bool)],
        guestDir: String = VMGuestBranding.nucleic.guestPaths.gitHome
    ) throws -> String {
        let credentials = WorkspaceGitCredentials(
            guestDirectory: guestDir,
            files: files.sorted { $0.key < $1.key }.map { relative, file in
                WorkspaceGitCredentials.File(
                    relativePath: relative, contents: Data(file.contents.utf8),
                    mode: file.executable ? 0o700 : 0o600)
            },
            environment: [:])
        let result = MacVMEngine.installScript(for: credentials, guest: .nucleic)
        return try #require(result)
    }

    /// OpenSSH refuses a private key whose file is group- or world-readable, so this is load-bearing.
    @Test func writesSecretsAsOwnerOnly() throws {
        let s = try script([".nucleic-github-id": ("PRIVATE KEY\n", false)])
        #expect(s.contains("chmod 600 '/tmp/.nucleic-git/.nucleic-github-id'"))
        #expect(s.contains("PRIVATE KEY"))
    }

    /// Contents are never escaped — they ride a *quoted* heredoc — so anything shell-special in a key
    /// or an ssh config must survive verbatim rather than expanding.
    @Test func contentsAreNotSubjectToExpansion() throws {
        let s = try script([".nucleic-ssh-config": ("ProxyCommand sh -c 'x $HOME `id`'\n", false)])
        #expect(s.contains("ProxyCommand sh -c 'x $HOME `id`'"))
        // Quoted (not bare) heredoc is what makes that safe.
        #expect(s.contains("<<'NUCLEIC_GIT_EOF_"))
    }

}

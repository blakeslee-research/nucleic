import Foundation
import Testing

@testable import NucleicCore

/// Covers the script that ships Managed Git's key material into a guest VM. The install itself needs a
/// booted guest, but the script it dispatches is pure and is where the interesting failure modes live:
/// wrong permissions on a private key (OpenSSH refuses it outright), a heredoc that eats the rest of
/// the script, or a stale key surviving into a re-provision.
@Suite("Mac VM managed git install script")
struct MacVMGitCredentialsTests {

    /// Stage a directory tree, run `installScript` over it, hand back the script.
    private func script(
        _ files: [String: (contents: String, executable: Bool)],
        guestDir: String = "/tmp/.nucleic-git"
    ) throws -> String {
        let stage = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nucleic-vmgit-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        for (relative, file) in files {
            let path = stage.appendingPathComponent(relative)
            try FileManager.default.createDirectory(
                at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
            FileManager.default.createFile(
                atPath: path.path, contents: Data(file.contents.utf8),
                attributes: [.posixPermissions: file.executable ? 0o700 : 0o600])
        }
        let result = MacVMEngine.installScript(stagedAt: stage.path, guestDir: guestDir)
        return try #require(result)
    }

    @Test func createsThePrivateGuestDirectory() throws {
        let s = try script([".nucleic-github-id": ("KEY\n", false)])
        #expect(s.contains("mkdir -p '/tmp/.nucleic-git'"))
        #expect(s.contains("chmod 700 '/tmp/.nucleic-git'"))
    }

    /// A re-provision must not leave a superseded key behind for git to pick up.
    @Test func clearsAnyPreviousInstall() throws {
        let s = try script([".nucleic-github-id": ("KEY\n", false)])
        #expect(s.contains("rm -rf '/tmp/.nucleic-git'"))
    }

    /// OpenSSH refuses a private key whose file is group- or world-readable, so this is load-bearing.
    @Test func writesSecretsAsOwnerOnly() throws {
        let s = try script([".nucleic-github-id": ("PRIVATE KEY\n", false)])
        #expect(s.contains("chmod 600 '/tmp/.nucleic-git/.nucleic-github-id'"))
        #expect(s.contains("PRIVATE KEY"))
    }

    /// The askpass helper is staged executable and has to stay that way — ssh execs it.
    @Test func keepsTheAskpassHelperExecutable() throws {
        let s = try script([
            ".nucleic-github-id": ("KEY\n", false),
            ".nucleic-ssh-askpass": ("#!/bin/sh\nexec cat /x\n", true),
        ])
        #expect(s.contains("chmod 700 '/tmp/.nucleic-git/.nucleic-ssh-askpass'"))
        #expect(s.contains("chmod 600 '/tmp/.nucleic-git/.nucleic-github-id'"))
    }

    /// `ghForceSSH` stages `.nucleic-gh/config.yml`, so the walk has to recurse.
    @Test func recreatesNestedDirectories() throws {
        let s = try script([".nucleic-gh/config.yml": ("git_protocol: ssh\n", false)])
        #expect(s.contains("mkdir -p '/tmp/.nucleic-git/.nucleic-gh'"))
        #expect(s.contains("cat > '/tmp/.nucleic-git/.nucleic-gh/config.yml'"))
    }

    /// Every heredoc must be terminated on its own line, or the shell swallows the rest of the script
    /// as data and the install silently writes one truncated file.
    @Test func everyHeredocIsBalanced() throws {
        let s = try script([
            ".nucleic-github-id": ("KEY\n", false),
            ".nucleic-ssh-config": ("Host x\n  Port 2222\n", false),
        ])
        let opens = s.components(separatedBy: "<<'").count - 1
        #expect(opens == 2)
        // Each terminator appears twice: once in the `<<'…'` opener, once on its closing line.
        let marker = try #require(
            s.components(separatedBy: "<<'").dropFirst().first?.components(separatedBy: "'").first)
        #expect(s.components(separatedBy: marker).count - 1 == 2 * opens)
    }

    /// A file lacking a trailing newline would otherwise fuse into its own terminator line.
    @Test func terminatorAlwaysStartsALine() throws {
        let s = try script([".nucleic-github-id": ("no-trailing-newline", false)])
        #expect(s.contains("no-trailing-newline\nNUCLEIC_GIT_EOF_"))
    }

    /// Contents are never escaped — they ride a *quoted* heredoc — so anything shell-special in a key
    /// or an ssh config must survive verbatim rather than expanding.
    @Test func contentsAreNotSubjectToExpansion() throws {
        let s = try script([".nucleic-ssh-config": ("ProxyCommand sh -c 'x $HOME `id`'\n", false)])
        #expect(s.contains("ProxyCommand sh -c 'x $HOME `id`'"))
        // Quoted (not bare) heredoc is what makes that safe.
        #expect(s.contains("<<'NUCLEIC_GIT_EOF_"))
    }

    /// A partial install is worse than none: git would get `user.signingkey` pointing at a file that
    /// was never written. `set -e` makes the guest report the failure instead.
    @Test func abortsOnTheFirstFailedStep() throws {
        let s = try script([".nucleic-github-id": ("KEY\n", false)])
        #expect(s.hasPrefix("set -e; "))
    }

    @Test func emptyStageStillPreparesTheDirectory() throws {
        let s = try script([:])
        #expect(s.contains("mkdir -p '/tmp/.nucleic-git'"))
        #expect(!s.contains("cat > "))
    }
}

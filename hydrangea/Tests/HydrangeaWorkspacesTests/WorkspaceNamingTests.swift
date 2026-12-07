import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// The shapes every name keeps. The embedding app pins its own byte-for-byte names (with its own
/// prefix) in its tests when its managers start reading a `WorkspaceNaming` (W4).
@Suite("Workspace naming")
struct WorkspaceNamingTests {
    private let beta = WorkspaceNaming(
        prefix: "acme", channelSuffix: "-beta", nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"])
    private let release = WorkspaceNaming(
        prefix: "acme", channelSuffix: "", nonReleaseSuffixes: ["-local", "-canary", "-beta", "-rc"])
    private let session = SessionID(rawValue: "ABCDEF12-3456-7890-ABCD-EF1234567890")

    @Test("session containers and VMs are lowercased and carry the channel suffix last")
    func sessionNames() {
        #expect(beta.sessionContainer(for: session) == "acme-abcdef12-beta")
        #expect(beta.vm(for: session, os: .macOS) == "acme-mac-abcdef12-beta")
        #expect(beta.vm(for: session, os: .linux) == "acme-lin-abcdef12-beta")
        #expect(release.sessionContainer(for: session) == "acme-abcdef12")
    }

    @Test("scratch prefixes are session-scoped and carry no suffix")
    func scratchNames() {
        #expect(beta.scratchNamePrefix == "acme-scr-")
        #expect(beta.scratchPrefix(for: session) == "acme-scr-abcdef12-")
    }

    @Test("control containers: primary, families, and the backend mapping")
    func controlNames() {
        #expect(beta.sharedControl == "acme-control-beta")
        #expect(beta.sharedControl(family: .xai) == "acme-control-xai-beta")
        #expect(beta.sharedControl(for: .claudeCode, split: false) == "acme-control-beta")
        #expect(beta.sharedControl(for: .claudeCode, split: true) == "acme-control-claude-beta")
        #expect(beta.sharedControl(for: .codexExec, split: true) == "acme-control-codex-beta")
        #expect(beta.sharedControl(for: .grok, split: true) == "acme-control-xai-beta")
        #expect(beta.sharedControl(for: .cursorAgent, split: true) == "acme-control-cursor-beta")
        #expect(beta.sharedControl(for: .antigravity, split: true) == "acme-control-google-beta")
        #expect(beta.sharedControl(for: .acp, split: true) == "acme-control-beta")

        #expect(beta.allSharedControls.count == 9)
        #expect(beta.allSharedControls.first == beta.sharedControl)
        #expect(Set(beta.allSharedControls).count == 9)
        #expect(beta.randomizedControls.count == 8)
        #expect(!beta.randomizedControls.contains(beta.sharedControl))
        #expect(beta.physicalControl(word: "wombat") == "acme-control-wombat-beta")
    }

    @Test("a release build owns untagged names; a channel build owns only its own")
    func ownership() {
        #expect(release.owns("acme-abcdef12"))
        #expect(!release.owns("acme-abcdef12-beta"))
        #expect(!release.owns("acme-control-canary"))
        #expect(beta.owns("acme-abcdef12-beta"))
        #expect(!beta.owns("acme-abcdef12"))
        #expect(!beta.owns("acme-abcdef12-rc"))
        // Every derived name is owned by the channel that derived it.
        for name in beta.allSharedControls + [beta.sessionContainer(for: session),
                                              beta.vm(for: session, os: .linux),
                                              beta.physicalControl(word: "noodle")] {
            #expect(beta.owns(name), "\(name)")
        }
    }
}

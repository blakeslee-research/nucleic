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

// The macOS container engine's host-neutral surface (C1 W5 move). The engine itself needs Apple
// silicon and a VM to run, so these cover only what it computes without one; the embedding app's
// tests pin its own configuration byte for byte.
#if os(macOS)
import Foundation
import HydrangeaWorkspaces
import Testing

@testable import HydrangeaWorkspacesDarwin

@Suite("Containerization workspace engine (C1 W5 move)")
struct ContainerizationWorkspaceEngineTests {
    @Test("image references split into host, repository and tag")
    func parsesImageReferences() throws {
        let tagged = try ContainerizationWorkspaceEngine.parseImageRef("ghcr.io/acme/sandbox:v3")
        #expect(tagged.host == "ghcr.io" && tagged.repo == "acme/sandbox" && tagged.tag == "v3")
        let bare = try ContainerizationWorkspaceEngine.parseImageRef("ghcr.io/acme/kernel")
        #expect(bare.tag == "latest")
        #expect(throws: (any Error).self) {
            try ContainerizationWorkspaceEngine.parseImageRef("no-registry-ref")
        }
    }

    @Test("cache file stems are filesystem-safe")
    func sanitizesReferences() {
        #expect(ContainerizationWorkspaceEngine.sanitizeRef("ghcr.io/acme/sandbox:v3") == "ghcr.io_acme_sandbox_v3")
    }

    @Test("the generic kernel-pull hints name the reference and no product")
    func genericKernelPullHints() {
        let hints = ContainerizationWorkspaceEngine.KernelPullHints.generic
        let rejected = hints.credentialRejected("ghcr.io/acme/kernel:1")
        let missing = hints.privateWithoutCredential("ghcr.io/acme/kernel:1")
        #expect(rejected.contains("ghcr.io/acme/kernel:1"))
        #expect(missing.contains("ghcr.io/acme/kernel:1"))
        #expect(!rejected.contains("Settings") && !missing.contains("Settings"))
    }

    @Test("artifact pull errors keep their wording")
    func artifactFetchErrors() {
        #expect(OCIBlobArtifact.FetchError.noLayer(ref: "acme/kernel:1").description
            == "acme/kernel:1 has no layer blob to download")
        #expect(OCIBlobArtifact.FetchError.authFailed(ref: "ghcr.io/acme/kernel", hadToken: true)
            .description.hasPrefix("could not authenticate to ghcr.io/acme/kernel"))
    }
}
#endif

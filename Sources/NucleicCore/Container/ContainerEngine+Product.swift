// The app's names for the Apple-containerization engine and its helpers, which moved into the SDK's
// macOS-only HydrangeaWorkspacesDarwin target in the C1 W5 move
// (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.1), plus the one product value the move pulled out
// of them: whose credential a single-blob artifact pull presents. Every other engine input is
// `ContainerEngine.Configuration.nucleic` (NucleicWorkspaceProvisioner.swift). Linux and Windows have
// the LinuxSupport.swift mirrors instead.
#if canImport(Containerization)
import Foundation
import HydrangeaWorkspacesDarwin

/// The app's name for the SDK engine, so no call site changed.
public typealias ContainerEngine = ContainerizationWorkspaceEngine
/// The engine's error taxonomy (the Windows and Linux mirror in LinuxSupport.swift keeps the same cases).
public typealias ContainerError = HydrangeaWorkspacesDarwin.ContainerError
/// A guest process as a ``ProcessHandle`` (the attached-run activity observer reaches it by this name).
public typealias ContainerizedProcessHandle = HydrangeaWorkspacesDarwin.ContainerizedProcessHandle

/// The credential a single-blob artifact pull (the sandbox kernel, the Linux VM's kernel and rootfs)
/// presents, byte for byte the precedence the app's `OCIArtifact` read before the move: an explicit
/// token, else `NUCLEIC_REGISTRY_TOKEN`, else the app's GitHub token, else anonymous; the username
/// from `NUCLEIC_REGISTRY_USER`, else the configured `registryUsername`, else the repository's owner
/// segment, else `x-access-token`. Unlike ``NucleicRegistryCredentials`` it is not scoped to the
/// sandbox image's registry, as it never was.
struct NucleicArtifactCredentials: WorkspaceRegistryCredentials {
    var explicitToken: String? = nil

    func credential(for reference: String) -> WorkspaceRegistryCredential? {
        let env = ProcessInfo.processInfo.environment
        let token: String? = explicitToken.flatMap { $0.isEmpty ? nil : $0 }
            ?? env["NUCLEIC_REGISTRY_TOKEN"].flatMap { $0.isEmpty ? nil : $0 }
            ?? GitHubCredentialStore.loadToken().flatMap { $0.isEmpty ? nil : $0 }
        guard let token else { return nil }
        let repo = (try? ContainerEngine.parseImageRef(reference))?.repo
        let owner = repo?.split(separator: "/").first.map(String.init)
        let username = env["NUCLEIC_REGISTRY_USER"].flatMap { $0.isEmpty ? nil : $0 }
            ?? ContainerServiceSettings.registryUsername
            ?? owner
            ?? "x-access-token"
        return WorkspaceRegistryCredential(username: username, token: token)
    }
}

/// The app's single-blob artifact pull (the Linux VM's artifact cache calls it by this name): the
/// SDK's ``OCIBlobArtifact`` with the app's credential precedence.
enum OCIArtifact {
    typealias FetchError = OCIBlobArtifact.FetchError

    static func resolveLayerDigest(imageRef: String, explicitToken: String? = nil) async throws -> String {
        try await OCIBlobArtifact.resolveLayerDigest(
            imageRef: imageRef,
            credential: NucleicArtifactCredentials(explicitToken: explicitToken).credential(for: imageRef))
    }

    @discardableResult
    static func fetchSingleBlob(imageRef: String, to dest: URL, explicitToken: String? = nil) async throws
        -> String
    {
        try await OCIBlobArtifact.fetchSingleBlob(
            imageRef: imageRef, to: dest,
            credential: NucleicArtifactCredentials(explicitToken: explicitToken).credential(for: imageRef))
    }
}
#endif

import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.20: the per-class consents, the borrower's offer builder and the grantor's resolver.
@Suite("C5 lease policy: settings defaults, offer builder, spec resolver")
struct WorkspaceLeasePolicyTests {
    private let session = SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001")
    private let worktree = WorkspaceLeaseWorktree(
        sessionID: SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001"),
        projectUUID: UUID(uuidString: "00000000-0000-4000-8000-0000000000AA")!,
        guestPath: "/work/tree")

    private func container(
        role: WorkspaceClass = .scratchContainer, name: String = "nucleic-a1b2c3d4-scratch-1",
        uid: Int? = nil
    ) -> WorkspaceSpec {
        .container(ContainerSpec(
            name: name, image: "ghcr.io/example/img:1", mounts: [.init(host: "/h", container: "/h", readOnly: false)],
            workdir: "/work/tree", env: ["K": "V"], idleTimeout: 60, agentHomeStaging: "",
            agentHomeWritable: "", cpus: 6, memoryGiB: 12, runAsUID: uid, runAsGID: uid, role: role))
    }

    private func vm(_ os: WorkspaceGuestOS) -> WorkspaceSpec {
        .vm(VMSpec(
            name: "nucleic-vm-1", guestOS: os, cpus: 8, memoryGiB: 16, diskGiB: 80,
            mounts: [.init(host: "/h", name: "share", readOnly: false)], workdir: "/work/tree",
            env: ["A": "B"], idleTimeout: 60, guestUser: "me",
            baseImage: VMBaseImageRef(guestOS: os, variant: "pinned")))
    }

    private let defaults = PolicyWorkspaceLeaseSpecResolver.Defaults(containerImage: "default-img")

    private func resolver(
        _ policy: WorkspaceLeaseServePolicy, arch: String = "arm64", emulated: Set<String> = []
    ) -> PolicyWorkspaceLeaseSpecResolver {
        PolicyWorkspaceLeaseSpecResolver(
            policy: { policy }, hostArchitecture: arch, emulatedArchitectures: emulated,
            defaults: defaults)
    }

    private func offer(_ spec: WorkspaceLeaseSpec) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(leaseID: UUID(), sessionID: session, ownerGeneration: 3, spec: spec)
    }

    // MARK: defaults

    // MARK: the borrower's offer

    @Test("an offer is built only for a class the borrow policy allows")
    func borrowRefusal() throws {
        let off = WorkspaceLeaseOfferBuilder(borrow: .off, architecture: "arm64")
        for spec in [container(), vm(.linux), vm(.macOS)] {
            #expect(throws: WorkspaceLeaseRefusalError.self) {
                _ = try off.offer(for: spec, session: session, ownerGeneration: 3, worktree: worktree)
            }
        }
        // A refusal for a class that is off names `servingDisabled`; the host is `unsupportedClass`.
        do { _ = try off.offer(for: container(), session: session, ownerGeneration: 3, worktree: nil) }
        catch let error as WorkspaceLeaseRefusalError { #expect(error.reason == .servingDisabled) }
        do { _ = try off.offer(for: .host, session: session, ownerGeneration: 3, worktree: nil) }
        catch let error as WorkspaceLeaseRefusalError { #expect(error.reason == .unsupportedClass) }

        // Only the opted-in class is built.
        let linux = WorkspaceLeaseOfferBuilder(
            borrow: WorkspaceLeaseBorrowPolicy(classes: [.linuxVM]), architecture: "aarch64")
        _ = try linux.offer(for: vm(.linux), session: session, ownerGeneration: 3, worktree: worktree)
        #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try linux.offer(for: vm(.macOS), session: session, ownerGeneration: 3, worktree: worktree)
        }
        #expect(throws: WorkspaceLeaseRefusalError.self) {
            _ = try linux.offer(for: container(), session: session, ownerGeneration: 3, worktree: worktree)
        }
    }

    // MARK: the grantor's resolver

    @Test("a class the policy does not serve is refused servingDisabled; the host unsupportedClass")
    func serveRefusal() async throws {
        let all = Set(WorkspaceClass.allCases)
        let cases: [(String, WorkspaceLeaseServePolicy, WorkspaceLeaseRefusal)] = [
            ("scratchContainer", .off, .servingDisabled),
            ("scratchContainer", WorkspaceLeaseServePolicy(classes: [.linuxVM]), .servingDisabled),
            ("linuxVM", WorkspaceLeaseServePolicy(classes: [.scratchContainer, .macOSVM]), .servingDisabled),
            ("macOSVM", .off, .servingDisabled),
            ("host", WorkspaceLeaseServePolicy(classes: all), .unsupportedClass),
            ("quantumVM", WorkspaceLeaseServePolicy(classes: all), .unsupportedClass),
        ]
        for (kind, policy, reason) in cases {
            let spec = WorkspaceLeaseSpec(workspaceClass: kind, architectures: ["arm64"], logicalName: "n")
            do {
                _ = try await resolver(policy).resolve(spec, for: offer(spec))
                Issue.record("\(kind) resolved under \(policy.classes)")
            } catch let error as WorkspaceLeaseRefusalError {
                #expect(error.reason == reason, "\(kind): \(error.reason.rawValue)")
            }
        }
    }

}

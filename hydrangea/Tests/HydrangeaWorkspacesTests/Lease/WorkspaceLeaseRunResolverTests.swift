import Foundation
import HydrangeaProtocol
import HydrangeaWorkspaces
import Testing

/// C5 §8.21 / brief C3: the run-capable wrapper over the grantor's resolver.
@Suite("C5 run lease resolver: control socket, agent home, exec leases untouched")
struct WorkspaceLeaseRunResolverTests {
    private let session = SessionID(rawValue: "A1B2C3D4-0000-4000-8000-000000000001")
    private let directory = "/run/hydrangead/ws"

    private func policy(_ classes: Set<WorkspaceClass>) -> PolicyWorkspaceLeaseSpecResolver {
        PolicyWorkspaceLeaseSpecResolver(
            policy: { WorkspaceLeaseServePolicy(classes: classes) }, hostArchitecture: "arm64",
            defaults: .init(containerImage: "default-img"))
    }

    private func offer(
        _ workspaceClass: WorkspaceClass, name: String = "agent-box"
    ) -> WorkspaceLeaseOffer {
        WorkspaceLeaseOffer(
            leaseID: UUID(), sessionID: session, ownerGeneration: 3,
            spec: WorkspaceLeaseSpec(
                workspaceClass: workspaceClass.rawValue, architectures: ["arm64"],
                logicalName: name, worktree: WorkspaceLeaseWorktree(
                    sessionID: session, projectUUID: UUID(), guestPath: "/work/tree")))
    }

    private func container(_ resolution: WorkspaceLeaseResolution) throws -> ContainerSpec {
        guard case .container(let spec) = resolution.spec else {
            Issue.record("not a container"); throw CancellationError()
        }
        return spec
    }

    @Test("a container run gets the control socket at <dir>/<hostedName>.sock and the agent home")
    func runGetsControlSocketAndAgentHome() async throws {
        let base = policy([.sessionContainer])
        let resolver = RunWorkspaceLeaseSpecResolver(base: base, socketDirectory: directory)
        let request = offer(.sessionContainer)
        let resolved = try await resolver.resolve(request.spec, for: request)
        let spec = try container(resolved)
        let hosted = WorkspaceLeaseNaming.hostedName(session: session, logicalName: "agent-box")
        #expect(spec.name == hosted)
        let control = try #require(spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName))
        #expect(control.hostPath == "\(directory)/\(hosted).sock")
        #expect(spec.relayedSockets.count == 1)
        #expect(spec.agentHomeStaging == "/run/hydrangea/agent-home-staging")
        #expect(spec.agentHomeWritable == "/run/hydrangea/agent-home")
        #expect(spec.role == .sessionContainer)

        // Nothing else moves: the base's image, caps, env, workdir and architecture carry through.
        let plain = try container(try await base.resolve(request.spec, for: request))
        #expect(spec.image == plain.image && spec.workdir == plain.workdir)
        #expect(spec.cpus == plain.cpus && spec.memoryGiB == plain.memoryGiB)
        #expect(spec.env == plain.env && spec.mounts == plain.mounts)
        #expect(spec.idleTimeout == plain.idleTimeout && spec.extensions == plain.extensions)
        let direct = try await base.resolve(request.spec, for: request)
        #expect(resolved.architecture == direct.architecture)
        #expect(resolved.guestWorktreePath == direct.guestWorktreePath)
    }

    @Test("the requested role survives, so the server's class match holds")
    func roleIsTheBases() async throws {
        let resolver = RunWorkspaceLeaseSpecResolver(
            base: policy([.scratchContainer]), socketDirectory: directory)
        let request = offer(.scratchContainer)
        let spec = try container(try await resolver.resolve(request.spec, for: request))
        #expect(spec.role == .scratchContainer)
        #expect(spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName) != nil)
    }

    @Test("an offer that is not a run resolves byte for byte as the base resolves it")
    func execLeasesAreUntouched() async throws {
        let base = policy([.sessionContainer, .linuxVM])
        let resolver = RunWorkspaceLeaseSpecResolver(
            base: base, socketDirectory: directory, isRun: { _ in false })
        for kind in [WorkspaceClass.sessionContainer, .linuxVM] {
            let request = offer(kind)
            let wrapped = try await resolver.resolve(request.spec, for: request)
            let plain = try await base.resolve(request.spec, for: request)
            #expect(String(describing: wrapped.spec) == String(describing: plain.spec))
            #expect(wrapped.architecture == plain.architecture)
            #expect(wrapped.emulated == plain.emulated)
            #expect(wrapped.guestWorktreePath == plain.guestWorktreePath)
            if case .container(let spec) = wrapped.spec {
                #expect(spec.relayedSockets.isEmpty)
                #expect(spec.agentHomeStaging.isEmpty && spec.agentHomeWritable.isEmpty)
            }
        }
    }

    @Test("the host says which offers are runs")
    func intentIsTheHosts() async throws {
        let resolver = RunWorkspaceLeaseSpecResolver(
            base: policy([.sessionContainer]), socketDirectory: directory,
            isRun: { $0.spec.logicalName.hasPrefix("run-") })
        let run = offer(.sessionContainer, name: "run-1")
        let exec = offer(.sessionContainer, name: "build")
        #expect(try container(try await resolver.resolve(run.spec, for: run)).relayedSockets.count == 1)
        #expect(try container(try await resolver.resolve(exec.spec, for: exec)).relayedSockets.isEmpty)
    }

    @Test("a run on a VM class is refused unsupportedClass")
    func vmRunIsRefused() async {
        let resolver = RunWorkspaceLeaseSpecResolver(
            base: policy([.linuxVM, .macOSVM]), socketDirectory: directory)
        for kind in [WorkspaceClass.linuxVM, .macOSVM] {
            let request = offer(kind)
            do {
                _ = try await resolver.resolve(request.spec, for: request)
                Issue.record("a VM run resolved")
            } catch let error as WorkspaceLeaseRefusalError {
                #expect(error.reason == .unsupportedClass)
            } catch {
                Issue.record("unexpected \(error)")
            }
        }
    }

    @Test("the base's refusals come first")
    func baseRefusalsSurface() async {
        let resolver = RunWorkspaceLeaseSpecResolver(base: policy([]), socketDirectory: directory)
        let request = offer(.sessionContainer)
        do {
            _ = try await resolver.resolve(request.spec, for: request)
            Issue.record("an unserved class resolved")
        } catch let error as WorkspaceLeaseRefusalError {
            #expect(error.reason == .servingDisabled)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("the socket path stays under 104 bytes, and a longer one is refused")
    func socketPathLimit() async throws {
        let longestName = String(repeating: "x", count: 80)
        let request = offer(.sessionContainer, name: longestName)
        // The hosted name is at most `lease-` + 8 + `-` + 40 = 55 bytes; with `.sock` that is 60.
        let short = RunWorkspaceLeaseSpecResolver(
            base: policy([.sessionContainer]), socketDirectory: "/run/hydrangead/ws")
        let spec = try container(try await short.resolve(request.spec, for: request))
        let path = try #require(spec.relayedSocket(named: WorkspaceGuestContract.controlSocketName)).hostPath
        #expect(path.utf8.count < RunWorkspaceLeaseSpecResolver.maxSocketPathBytes)

        let deep = "/var/lib/a/very/long/application-support/directory/that/overflows/sun_path"
        let long = RunWorkspaceLeaseSpecResolver(base: policy([.sessionContainer]), socketDirectory: deep)
        do {
            _ = try await long.resolve(request.spec, for: request)
            Issue.record("an over-long socket path resolved")
        } catch let error as WorkspaceLeaseRefusalError {
            #expect(error.reason == .workspaceFailed)
        }
    }

    @Test("a base that already relays a control socket and an agent home keeps both")
    func existingChannelIsKept() async throws {
        struct Relaying: WorkspaceLeaseSpecResolver {
            func resolve(_ spec: WorkspaceLeaseSpec, for offer: WorkspaceLeaseOffer) async throws
                -> WorkspaceLeaseResolution
            {
                WorkspaceLeaseResolution(
                    spec: .container(ContainerSpec(
                        name: "box", image: "img", mounts: [], workdir: "/", env: [:],
                        idleTimeout: 60, agentHomeStaging: "/s", agentHomeWritable: "/w",
                        relayedSockets: [.init(
                            name: WorkspaceGuestContract.controlSocketName, hostPath: "/tmp/own.sock")])),
                    architecture: "arm64")
            }
        }
        let resolver = RunWorkspaceLeaseSpecResolver(base: Relaying(), socketDirectory: directory)
        let request = offer(.sessionContainer)
        let spec = try container(try await resolver.resolve(request.spec, for: request))
        #expect(spec.relayedSockets.count == 1)
        #expect(spec.relayedSockets.first?.hostPath == "/tmp/own.sock")
        #expect(spec.agentHomeStaging == "/s" && spec.agentHomeWritable == "/w")
    }
}

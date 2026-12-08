import Foundation
import HydrangeaProtocol
import Testing

@testable import NucleicCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

// H3 landing 1b, the origin pin (plan section 4, proof rows R7 to R9 and R11): Git LFS goes where the pin says. Every push of
// a project that is not exempt pins `lfs.url` and `lfs.pushurl` as fixed `-c` entries (so neither `.lfsconfig` nor the
// repository's own keys choose the server, and a caller's own entry is refused), the endpoint check looks at exactly those
// two, and a registered pin also pins the endpoint on every staging or checkout call (D-7). The stand-in for git-lfs records
// its argv and the variable git gives it; R9 runs the real git-lfs against two loopback ports nothing listens on.

#if DEBUG && !os(Windows)

@Suite("Origin pin: Git LFS endpoints", .serialized, .hostGitTestTrust, .localGitTransport)
struct OriginPinLFSTests {
    init() {
        TestProcessGuards.install()
    }

    /// The real git-lfs on this machine (R9 and R10 use it); nil when it is not installed.
    static let realGitLFS: String? = ["/opt/homebrew/bin/git-lfs", "/usr/local/bin/git-lfs", "/usr/bin/git-lfs"]
        .first { FileManager.default.isExecutableFile(atPath: $0) }

    /// A project whose repository routes `*.bin` to LFS, whose own settings and `.lfsconfig` name other LFS servers (an
    /// agent's), and a pin at a `ssh://` address of `good.git` (the push goes through a stand-in for ssh that runs the
    /// command on this Mac, as the existing LFS runner test does).
    private struct LFSProject {
        let fixture: PinFixture
        let scratch: String
        let bin: String
        let log: String
        let ssh: String
        let pin: HostGitOriginPin
    }

    private func lfsProject(realGitLFS: String? = nil, pinLFSURL: String? = nil) async throws -> LFSProject {
        let f = try await PinFixture.make()
        let scratch = NSTemporaryDirectory() + "/nucleic-tests-pin-lfs-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: scratch + "/bin", withIntermediateDirectories: true)
        let log = scratch + "/lfs.log"
        let bin = scratch + "/bin"
        if realGitLFS == nil {
            try writeScript(
                bin + "/git-lfs",
                "#!/bin/sh\n{\n  echo \"argv:$*\"\n  echo \"params:$GIT_CONFIG_PARAMETERS\"\n} >> '\(log)'\n")
        }
        for key in ["clean", "smudge"] {
            try f.agentSets("filter.lfs.\(key)", "git-lfs \(key) -- %f")
        }
        try f.agentSets("filter.lfs.process", "git-lfs filter-process")
        try f.agentSets("filter.lfs.required", "true")
        try f.repo.write(".gitattributes", "*.bin filter=lfs diff=lfs merge=lfs -text\n")
        _ = try PinPlain.run(["add", ".gitattributes"], in: f.repo.root)
        _ = try PinPlain.run(["commit", "-q", "-m", "route binaries to LFS"], in: f.repo.root)
        // The agent's choices: LFS servers in `.lfsconfig` and in the repository's own settings.
        try f.repo.write(
            ".lfsconfig",
            "[lfs]\n\turl = http://127.0.0.1:1/agent-lfs\n\tpushurl = http://127.0.0.1:1/agent-lfs-push\n")
        let address = "ssh://lfs.example.invalid" + f.good
        try f.agentSets("remote.\(address).lfsurl", "http://127.0.0.1:1/agent-remote-lfs")
        try f.agentSets("lfs.url", "http://127.0.0.1:1/agent-config-lfs")
        let ssh = scratch + "/fake-ssh"
        try writeScript(
            ssh,
            "#!/bin/sh\nwhile [ $# -gt 0 ]; do\n  case \"$1\" in\n    -o|-p|-i|-l|-F) shift 2 ;;\n    -*) shift ;;\n    *) break ;;\n  esac\ndone\nshift\nexec sh -c \"$*\"\n")
        var pin = f.pin(address)
        pin.lfsURL = pinLFSURL
        try f.register(pin)
        return LFSProject(fixture: f, scratch: scratch, bin: bin, log: log, ssh: ssh, pin: pin)
    }

    private func writeScript(_ path: String, _ text: String) throws {
        try Data(text.utf8).write(to: URL(fileURLWithPath: path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    }

    private func lines(_ path: String) -> [String] {
        ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    /// R7. A push of a project that is not exempt carries `-c lfs.url=…` and `-c lfs.pushurl=…` after the caller's own
    /// options, the stand-in for git-lfs receives both in `GIT_CONFIG_PARAMETERS` and is started with the pinned address,
    /// whatever `.lfsconfig`, `lfs.url` and `remote.<address>.lfsurl` in the repository say. Fails with
    /// `GitRunner.originLFSEndpoints` returning nil (proof row R7): no pin is passed on and the stand-in sees none.
    @Test(.timeLimit(.minutes(2))) func aSandboxedPushPinsBothLFSEndpoints() async throws {
        let p = try await lfsProject()
        defer { p.fixture.unregister(); try? FileManager.default.removeItem(atPath: p.scratch) }
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        let expected = try #require(HostGitOriginPinRules.derivedLFSEndpoint(for: p.pin.fetchURL))
        let result = try await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            try await HostGitLFS.$testSearchPath.withValue([p.bin]) {
                try await p.fixture.repo.git.run(
                    HostGitOriginPinArguments.push(p.pin, source: "HEAD", branch: "main"), in: p.fixture.repo.root,
                    env: ["GIT_SSH_COMMAND": "'\(p.ssh)'"])
            }
        }
        #expect(result.ok, "\(result.stderr)")
        let push = try #require(spawned.spawns(verb: "push").first { $0.contains("--end-of-options") })
        #expect(push.contains("lfs.url=\(expected)"), "the push does not pin lfs.url")
        #expect(push.contains("lfs.pushurl=\(expected)"), "the push does not pin lfs.pushurl")
        let marker = try #require(push.firstIndex(of: "--end-of-options"))
        #expect(push.firstIndex(of: "lfs.url=\(expected)").map { $0 < marker } ?? false)

        let recorded = lines(p.log)
        #expect(recorded.contains("argv:push \(p.pin.fetchURL) HEAD"), "git-lfs was not started with the pinned address")
        let params = try #require(recorded.first { $0.hasPrefix("params:") })
        #expect(params.contains("lfs.url=\(expected)") && params.contains("lfs.pushurl=\(expected)"))
        let agentLeaked = params.contains("agent-")
        #expect(!agentLeaked, "an agent's endpoint reached git-lfs")
    }

    /// R8. A caller's own `lfs.url` or `lfs.pushurl` (a leading `-c` or a `GIT_CONFIG_COUNT` entry) is refused as a fixed
    /// key of a pinned push, before git starts. Fails with the endpoint pairs appended to `variable` instead of `fixed` in
    /// `prepare` (HostGitHardening.swift, proof row R8).
    @Test(.timeLimit(.minutes(2))) func aCallersLFSEndpointIsRefused() async throws {
        let p = try await lfsProject()
        defer { p.fixture.unregister(); try? FileManager.default.removeItem(atPath: p.scratch) }
        let spawned = PinSpawned()
        let record: @Sendable ([String]) -> Void = { spawned.add($0) }
        let push = HostGitOriginPinArguments.push(p.pin, source: "HEAD", branch: "main")
        let leading = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            await pinRefusedArgument {
                try await p.fixture.repo.git.run(["-c", "lfs.url=https://other.example.invalid/x"] + push, in: p.fixture.repo.root)
            }
        }
        #expect(leading == "-c lfs.url")
        let counted = await NucleicCore.GitRunner.HostGitTestHooks.$spawnedArguments.withValue(record) {
            await pinRefusedArgument {
                try await p.fixture.repo.git.run(
                    push, in: p.fixture.repo.root,
                    env: ["GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "lfs.pushurl",
                          "GIT_CONFIG_VALUE_0": "https://other.example.invalid/y"])
            }
        }
        #expect(counted == "-c lfs.pushurl")
        #expect(spawned.spawns(verb: "push").isEmpty, "git was started for a refused call")
    }

    private static func sha256Hex(_ data: Data) throws -> String {
        let out = NSTemporaryDirectory() + "/nucleic-tests-pin-sha-" + UUID().uuidString
        try data.write(to: URL(fileURLWithPath: out))
        defer { try? FileManager.default.removeItem(atPath: out) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        process.arguments = ["-a", "256", out]
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        guard let hash = text.split(separator: " ").first, hash.count == 64 else {
            throw PinPlainError(description: "shasum failed")
        }
        return String(hash)
    }
}

#endif

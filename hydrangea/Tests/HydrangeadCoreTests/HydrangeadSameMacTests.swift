import Foundation
import HydrangeaCore
import HydrangeaNode
import Testing

@testable import HydrangeadCore

/// Node tenancy wave T0, the daemon's side of same-Mac coexistence (§3.11-§3.12): its own strict
/// LAN port and Bonjour name, the socket-path check, the host git cap's configuration, the
/// store-root claim at start, and agent mode's LaunchAgent (renderer, packaged reference, install
/// steps through an injected `launchctl`; nothing is ever loaded).
@Suite("hydrangead same-Mac coexistence", .serialized)
struct HydrangeadSameMacTests {
    static func decode(_ json: String) throws -> HydrangeadConfiguration {
        try JSONDecoder().decode(HydrangeadConfiguration.self, from: Data(json.utf8))
    }

    /// `hydrangea/packaging`, found from this file's location.
    static let packaging: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packaging", isDirectory: true)

    // MARK: Port and instance name

    @Test func theNewKeysAreOptionalAndAbsentKeepsTheOldShape() throws {
        let minimal = try Self.decode(#"{"version":1}"#)
        #expect(minimal.node.lanPort == nil)
        #expect(minimal.node.serviceName == nil)
        #expect(minimal.git == .init())
        #expect(!minimal.git.hostCapEnabled)
        #expect(minimal.hostGitCapDirectory == nil)
        #expect(minimal.lanPort == HydrangeadConfiguration.Node.platformDefaultLANPort)
        #if canImport(Darwin)
        #expect(minimal.lanPort == 43_770)
        #expect(minimal.lanListenerConfiguration?.port == 43_770)
        #expect(minimal.lanListenerConfiguration?.serviceName == minimal.serviceName)
        #else
        // Linux with nothing set: the listener keeps exactly its pre-T0 defaults.
        #expect(minimal.lanPort == nil)
        #expect(minimal.lanListenerConfiguration == nil)
        #endif
    }

    @Test func theDarwinDefaultPortIsOutsideTheAppsChannelSetAndTheTailnet() {
        let port = HydrangeadConfiguration.Node.darwinDefaultLANPort
        #expect(!(43_760...43_764).contains(port))
        #expect(port != 43_753)
    }

    @Test func aConfiguredPortAndNameReachTheNodesListener() throws {
        let configuration = try Self.decode(
            #"{"version":1,"hostName":"octopus","node":{"transports":["lan"],"lanPort":45000,"serviceName":"octopus agent"}}"#)
        #expect(configuration.node.lanPort == 45_000)
        #expect(configuration.lanPort == 45_000)
        #expect(configuration.serviceName == "octopus agent")
        let listener = try #require(configuration.lanListenerConfiguration)
        #expect(listener.port == 45_000)
        #if canImport(Darwin)
        #expect(listener.serviceName == "octopus agent")
        #else
        #expect(listener.serviceName == nil)  // NIO advertises nothing
        #endif
        let node = HydrangeadNodeFactory.configuration(configuration)
        #expect(node.transports.lanListener == listener)
        #expect(node.transports.enabled == [.lan])
    }

    @Test func portZeroAsksForAnEphemeralPort() throws {
        let configuration = try Self.decode(#"{"version":1,"node":{"lanPort":0}}"#)
        #expect(configuration.lanPort == 0)
        #expect(configuration.lanListenerConfiguration?.port == 0)
    }

    @Test func theDefaultInstanceNameIsTheHostsFirstLabelAndFitsDNSSD() {
        #expect(HydrangeadConfiguration.defaultServiceName(hostName: "octopus.local")
            == "octopus (hydrangead)")
        #expect(HydrangeadConfiguration.defaultServiceName(hostName: "atlas") == "atlas (hydrangead)")
        #expect(HydrangeadConfiguration.defaultServiceName(hostName: "") == "hydrangead (hydrangead)")
        let long = String(repeating: "é", count: 60)
        let name = HydrangeadConfiguration.defaultServiceName(hostName: long)
        #expect(name.utf8.count <= HydrangeadConfiguration.maxBonjourInstanceNameBytes)
        #expect(name.hasSuffix(" (hydrangead)"))
        let configuration = HydrangeadConfiguration(hostName: "octopus.local")
        #expect(configuration.serviceName == "octopus (hydrangead)")
    }

    @Test func badCoexistenceKeysAreRefused() {
        let tooLong = String(repeating: "a", count: 64)
        #expect(throws: HydrangeadConfigurationError.invalid("node.serviceName", tooLong)) {
            _ = try Self.decode(#"{"version":1,"node":{"serviceName":"\#(tooLong)"}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("node.serviceName", "")) {
            _ = try Self.decode(#"{"version":1,"node":{"serviceName":""}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("git.hostCapLimit", "0")) {
            _ = try Self.decode(#"{"version":1,"git":{"hostCapLimit":0}}"#)
        }
        #expect(throws: HydrangeadConfigurationError.invalid("git.hostCapDirectory", "relative")) {
            _ = try Self.decode(#"{"version":1,"git":{"hostCapDirectory":"relative"}}"#)
        }
    }

    // MARK: Git cap

    @Test func theHostGitCapIsOptInAndDefaultsToTheAppsDirectory() throws {
        let on = try Self.decode(#"{"version":1,"git":{"hostCap":true,"hostCapLimit":4}}"#)
        #expect(on.git.hostCapEnabled)
        #expect(on.git.hostCapLimit == 4)
        #expect(on.hostGitCapDirectory?.path == HydrangeaHostGitCap.defaultDirectory().path)
        let placed = try Self.decode(
            #"{"version":1,"git":{"hostCap":true,"hostCapDirectory":"/tmp/slots"}}"#)
        #expect(placed.hostGitCapDirectory?.path == "/tmp/slots")
        #expect(HydrangeadConfiguration.Git.defaultHostCapLimit == GitRunner.maxConcurrentSpawns)
    }

    // MARK: Sockets

    @Test func aSocketPathPastSunPathIsNamed() {
        let short = HydrangeadConfiguration(runtimeDirectory: "/run/hydrangead")
        #expect(short.socketPathProblems.isEmpty)
        let deep = "/tmp/" + String(repeating: "d", count: 120)
        let long = HydrangeadConfiguration(runtimeDirectory: deep)
        let problems = long.socketPathProblems
        #expect(problems.count == 2)  // control and tools; v0 is off
        #expect(problems.first?.contains("control socket") == true)
        #expect(problems.first?.contains("\(HydrangeadConfiguration.maxSocketPathBytes)-byte") == true)
    }

    @Test func startRefusesATooLongSocketPathBeforeTouchingAnything() async throws {
        let root = "/tmp/hyd-\(UUID().uuidString.prefix(8).lowercased())"
        defer { try? FileManager.default.removeItem(atPath: root) }
        let configuration = HydrangeadConfiguration(
            hostName: "test-host", stateDirectory: root + "/state",
            runtimeDirectory: root + "/" + String(repeating: "r", count: 120),
            naming: .init(prefix: "hydtest"))
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        await #expect(throws: HydrangeadStartError.self) { try await daemon.start() }
        #expect(!FileManager.default.fileExists(atPath: configuration.stateDirectory))
    }

    // MARK: Store-root claim at start

    @Test func startFailsClosedOnAStoreRootAnotherOpenerHolds() async throws {
        let (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let other = try HydrangeaStoreRootLock.acquire(
            storeRoot: configuration.nodeStoreRoot,
            holder: HydrangeaStoreRootHolder(pid: 4242, program: "Nucleic", version: "0.10.20"))
        defer { other.release() }
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        do {
            try await daemon.start()
            Issue.record("a daemon must not open a store root someone else holds")
        } catch let error as HydrangeaStoreRootLockError {
            guard case .held(_, let holder) = error else {
                Issue.record("expected .held, got \(error)")
                return
            }
            #expect(holder?.program == "Nucleic")
            #expect(holder?.pid == 4242)
        }
        #expect(daemon.startedNode == nil)
        // Nothing below the root was created by the refused start.
        let sessions = configuration.sessionsDirectory.path
        #expect(!FileManager.default.fileExists(atPath: sessions))
    }

    @Test func startRefusesARootLastClaimedByAnotherHostID() async throws {
        var (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        configuration.hostID = "mine"
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let earlier = try HydrangeaStoreRootLock.acquire(storeRoot: configuration.nodeStoreRoot)
        try earlier.recordHostID("someone-else")
        earlier.release()
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        await #expect(throws: HydrangeaStoreRootLockError.foreignHost(
            root: configuration.nodeStoreRoot.path, recorded: "someone-else", expected: "mine")) {
            try await daemon.start()
        }
        #expect(daemon.startedNode == nil)
    }

    @Test func aStartedDaemonHoldsItsRootAndRecordsItsHostID() async throws {
        let (configuration, root) = HydrangeadDaemonTests.temporaryConfiguration()
        defer {
            HydrangeaStoreRootLock.releaseProcessClaim(storeRoot: configuration.nodeStoreRoot)
            try? FileManager.default.removeItem(atPath: root)
        }
        let daemon = HydrangeadDaemon(configuration: configuration, plugins: HydrangeadPluginRegistry())
        try await daemon.start()
        let hostID = try #require(daemon.hostIdentifier)
        let claim = try #require(HydrangeaStoreRootLock.processClaim(storeRoot: configuration.nodeStoreRoot))
        #expect(claim.holder.program == "hydrangead")
        #expect(claim.holder.version == HydrangeadDaemon.version)
        #expect(HydrangeaStoreRootLock.readHolder(storeRoot: configuration.nodeStoreRoot)?.hostID == hostID)
        // A second opener (another node, here a strict claim) is refused while it runs.
        #expect(throws: HydrangeaStoreRootLockError.self) {
            _ = try HydrangeaStoreRootLock.acquire(storeRoot: configuration.nodeStoreRoot)
        }
        // The node's own rooted runtime (`live(root:)`) goes through the process claim, and so
        // shares this one instead of failing against it.
        #expect(try HydrangeaStoreRootLock.claimForProcess(storeRoot: configuration.nodeStoreRoot)
            === claim)
        let report = await daemon.check().rendered()
        #expect(report.contains("coexistence"))
        #expect(report.contains("held by this process"))
        await daemon.stop()
    }

    // MARK: Agent mode: paths, configuration, plist

    @Test func agentModePathsAreTheUsersAndShort() {
        let agent = HydrangeadLaunchAgent(home: "/Users/someone/")
        #expect(agent.home == "/Users/someone")
        #expect(agent.stateDirectory == "/Users/someone/Library/Application Support/Hydrangea/hydrangead")
        #expect(agent.runtimeDirectory == "/Users/someone/.hydrangea/run")
        #expect(agent.configurationPath == agent.stateDirectory + "/config.json")
        #expect(agent.plistPath
            == "/Users/someone/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist")
        #expect(agent.gitSlotsDirectory
            == HydrangeaHostGitCap.defaultDirectory(home: URL(fileURLWithPath: "/Users/someone")).path)
        #expect(HydrangeadLaunchAgent.domain(uid: 501) == "gui/501")
        // Never under the app's data root.
        #expect(!agent.stateDirectory.contains("Application Support/Nucleic"))
    }

    @Test func theAgentConfigurationDecodesWithTheAgentPathsAndFitsSunPath() throws {
        let agent = HydrangeadLaunchAgent(home: "/Users/a-fairly-long-account-name")
        let configuration = try Self.decode(agent.configurationJSON())
        #expect(configuration.stateDirectory == agent.stateDirectory)
        #expect(configuration.runtimeDirectory == agent.runtimeDirectory)
        #expect(configuration.node.transports == [.lan])
        #expect(configuration.node.lanPort == HydrangeadConfiguration.Node.darwinDefaultLANPort)
        #expect(configuration.git.hostCapEnabled)
        #expect(configuration.hostGitCapDirectory?.path == agent.gitSlotsDirectory)
        // Darwin's 104-byte sun_path is the binding limit for agent mode.
        #expect(configuration.controlSocketPath.utf8.count <= 103)
        #expect(configuration.toolSocketPath.utf8.count <= 103)
        let quoting = HydrangeadLaunchAgent(home: "/Users/with \"quote\"")
        #expect(try Self.decode(quoting.configurationJSON()).stateDirectory == quoting.stateDirectory)
    }

    @Test func thePackagedAgentPlistIsTheRenderersOutputForThePlaceholderHome() throws {
        let packaged = try String(
            contentsOf: Self.packaging.appendingPathComponent(
                "launchd/agent/xyz.blakeslee.hydrangea.hydrangead.plist"),
            encoding: .utf8)
        #expect(packaged == HydrangeadLaunchAgent(home: HydrangeadLaunchAgent.placeholderHome).plist())
    }

    @Test func theAgentPlistLints() throws {
        let agent = HydrangeadLaunchAgent(home: "/Users/someone", binary: "/opt/hyd & co/hydrangead")
        let plist = try #require(
            try PropertyListSerialization.propertyList(
                from: Data(agent.plist().utf8), format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "xyz.blakeslee.hydrangea.hydrangead")
        #expect(plist["ProgramArguments"] as? [String]
            == ["/opt/hyd & co/hydrangead", "--config", agent.configurationPath])
        #expect(plist["RunAtLoad"] as? Bool == true)
        #expect((plist["KeepAlive"] as? [String: Any])?["SuccessfulExit"] as? Bool == false)
        #expect(plist["ThrottleInterval"] as? Int == 3)
        #expect(plist["ProcessType"] as? String == "Background")
        #expect(plist["WorkingDirectory"] as? String == agent.stateDirectory)
        #expect(plist["StandardOutPath"] as? String == agent.logPath)
        #expect(plist["StandardErrorPath"] as? String == agent.logPath)
        for limits in ["SoftResourceLimits", "HardResourceLimits"] {
            #expect((plist[limits] as? [String: Any])?["NumberOfFiles"] as? Int == 65_536, "\(limits)")
        }
        // A per-user agent runs as the user: no account keys, and every path is absolute.
        #expect(plist["UserName"] == nil)
        #expect(plist["GroupName"] == nil)
        #expect((plist["WorkingDirectory"] as? String)?.hasPrefix("/") == true)
        #expect((plist["StandardOutPath"] as? String)?.hasPrefix("/") == true)
    }

    @Test func theAgentPlistSharesItsLabelAndLimitsWithTheSystemDaemon() throws {
        let data = try Data(contentsOf: Self.packaging.appendingPathComponent(
            "launchd/xyz.blakeslee.hydrangea.hydrangead.plist"))
        let system = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(system["Label"] as? String == HydrangeadLaunchAgent.label)
        #expect((system["SoftResourceLimits"] as? [String: Any])?["NumberOfFiles"] as? Int
            == HydrangeadLaunchAgent.fileLimit)
        #expect(system["ThrottleInterval"] as? Int == 3)
    }

    // MARK: install --user / uninstall --user

    @Test func installAndUninstallArgumentsParse() throws {
        let install = try HydrangeadLaunchAgentCommand.parse(
            action: .install, ["--user", "--print", "--binary", "/opt/hydrangead"])
        #expect(install.printOnly)
        #expect(install.load)
        #expect(install.binary == "/opt/hydrangead")
        let quiet = try HydrangeadLaunchAgentCommand.parse(action: .install, ["--user", "--no-load"])
        #expect(!quiet.load)
        #expect(!quiet.printOnly)
        let uninstall = try HydrangeadLaunchAgentCommand.parse(action: .uninstall, ["--user"])
        #expect(uninstall.action == .uninstall)

        #expect(throws: HydrangeadLaunchAgentCommand.UsageError.self) {
            try HydrangeadLaunchAgentCommand.parse(action: .install, [])  // --user is required
        }
        #expect(throws: HydrangeadLaunchAgentCommand.UsageError.self) {
            try HydrangeadLaunchAgentCommand.parse(action: .install, ["--user", "--binary", "relative"])
        }
        #expect(throws: HydrangeadLaunchAgentCommand.UsageError.self) {
            try HydrangeadLaunchAgentCommand.parse(action: .uninstall, ["--user", "--binary", "/x"])
        }
        #expect(throws: HydrangeadLaunchAgentCommand.UsageError.self) {
            try HydrangeadLaunchAgentCommand.parse(action: .install, ["--user", "--system"])
        }
    }

    /// Records every `launchctl` invocation and answers with the scripted statuses.
    final class FakeLaunchctl: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [[String]] = []
        let bootstrapStatus: Int32

        init(bootstrapStatus: Int32 = 0) { self.bootstrapStatus = bootstrapStatus }

        var calls: [[String]] { lock.withLock { recorded } }

        var runner: HydrangeadLaunchAgentInstaller.Launchctl {
            { [self] arguments in
                lock.withLock { recorded.append(arguments) }
                return arguments.first == "bootstrap" ? bootstrapStatus : 0
            }
        }
    }

    private func temporaryHome() -> String {
        "/tmp/hyd-home-\(UUID().uuidString.prefix(8).lowercased())"
    }

    @Test func installWritesThePlistAndConfigurationAndBootstrapsIntoTheGuiDomain() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agent = HydrangeadLaunchAgent(home: home, binary: "/usr/local/bin/hydrangead")
        let launchctl = FakeLaunchctl()
        let installer = HydrangeadLaunchAgentInstaller(agent: agent, uid: 501, launchctl: launchctl.runner)
        let done = try installer.install(load: true)
        #expect(try String(contentsOfFile: agent.plistPath, encoding: .utf8) == agent.plist())
        #expect(try String(contentsOfFile: agent.configurationPath, encoding: .utf8)
            == agent.configurationJSON())
        let mode = try FileManager.default.attributesOfItem(atPath: agent.runtimeDirectory)[.posixPermissions]
        #expect((mode as? NSNumber)?.intValue == 0o700)
        #expect(launchctl.calls == [
            ["bootout", "gui/501/xyz.blakeslee.hydrangea.hydrangead"],
            ["bootstrap", "gui/501", agent.plistPath],
        ])
        #expect(done.last == "loaded gui/501/xyz.blakeslee.hydrangea.hydrangead")

        // A second install keeps the operator's configuration.
        try Data(#"{"version":1,"hostName":"edited"}"#.utf8).write(
            to: URL(fileURLWithPath: agent.configurationPath))
        _ = try installer.install(load: false)
        #expect(try String(contentsOfFile: agent.configurationPath, encoding: .utf8)
            .contains("edited"))
        #expect(launchctl.calls.count == 2)  // --no-load reached no launchctl
    }

    @Test func aFailedBootstrapIsReported() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agent = HydrangeadLaunchAgent(home: home)
        let installer = HydrangeadLaunchAgentInstaller(
            agent: agent, uid: 501, launchctl: FakeLaunchctl(bootstrapStatus: 5).runner)
        #expect(throws: HydrangeadLaunchAgentInstaller.Failure.self) {
            _ = try installer.install(load: true)
        }
    }

    @Test func uninstallBootsOutAndRemovesThePlistButKeepsTheState() throws {
        let home = temporaryHome()
        defer { try? FileManager.default.removeItem(atPath: home) }
        let agent = HydrangeadLaunchAgent(home: home)
        let launchctl = FakeLaunchctl()
        let installer = HydrangeadLaunchAgentInstaller(agent: agent, uid: 502, launchctl: launchctl.runner)
        _ = try installer.install(load: false)
        #expect(installer.uninstallSteps(unload: true).first
            == "launchctl bootout gui/502/xyz.blakeslee.hydrangea.hydrangead")
        _ = try installer.uninstall(unload: true)
        #expect(launchctl.calls == [["bootout", "gui/502/xyz.blakeslee.hydrangea.hydrangead"]])
        #expect(!FileManager.default.fileExists(atPath: agent.plistPath))
        #expect(FileManager.default.fileExists(atPath: agent.configurationPath))
    }

    // MARK: --check

    @Test func checkReportsTheModeAndCoexistence() {
        let agent = HydrangeadLaunchAgent(home: "/Users/someone")
        let agentConfiguration = HydrangeadConfiguration(
            stateDirectory: agent.stateDirectory, runtimeDirectory: agent.runtimeDirectory)
        let mode = HydrangeadCoexistence.mode(
            configuration: agentConfiguration, home: "/Users/someone", euid: 501)
        #if canImport(Darwin)
        #expect(mode.hasPrefix("agent"))
        #expect(HydrangeadCoexistence.mode(
            configuration: HydrangeadConfiguration(stateDirectory: "/var/db/hydrangead"),
            home: "/Users/someone", euid: 0).hasPrefix("daemon"))
        #else
        #expect(mode.hasPrefix("service"))
        #endif
        let lines = HydrangeadCoexistence.lines(configuration: HydrangeadConfiguration(
            stateDirectory: "/tmp/hyd-never-\(UUID().uuidString.prefix(8))"))
        #expect(lines.contains { $0.contains("store claim:") && $0.contains("never claimed") })
        #expect(lines.contains { $0.hasPrefix("  sockets: within") })
        #expect(lines.contains { $0.contains("git: in-process gate") })
    }
}

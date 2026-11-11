import Foundation
import HydrangeaNode
import HydrangeadControl
import Testing

@testable import HydrangeadCore

#if canImport(Glibc)
import Glibc
#endif

/// Slice 7: the files that package the daemon agree with each other and with the configuration
/// the daemon reads, and a daemon's persistence follows its state directory.
@Suite struct HydrangeadPackagingTests {
    /// `hydrangea/packaging`, found from this file's location.
    static let packaging: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("packaging", isDirectory: true)

    static func text(_ path: String) throws -> String {
        try String(contentsOf: packaging.appendingPathComponent(path), encoding: .utf8)
    }

    /// The `key=value` assignments of a unit file, comments and section headers dropped.
    static func assignments(_ unit: String) -> [String: [String]] {
        var result: [String: [String]] = [:]
        for line in unit.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), !trimmed.hasPrefix("["),
                let separator = trimmed.firstIndex(of: "=")
            else { continue }
            result[String(trimmed[..<separator]), default: []]
                .append(String(trimmed[trimmed.index(after: separator)...]))
        }
        return result
    }

    @Test("the unit runs the daemon as its own account from the configuration the package installs")
    func unit() throws {
        let unit = Self.assignments(try Self.text("systemd/hydrangead.service"))
        #expect(unit["User"] == ["hydrangead"])
        #expect(unit["Group"] == ["hydrangead"])
        #expect(unit["ExecStart"] == ["/usr/bin/hydrangead --config /etc/hydrangead/config.json"])
        #expect(unit["StateDirectory"] == ["hydrangead"])
        #expect(unit["StateDirectoryMode"] == ["0700"])
        #expect(unit["RuntimeDirectory"] == ["hydrangead"])
        #expect(unit["RuntimeDirectoryMode"] == ["0710"])
        #expect(unit["LimitNOFILE"] == ["65536"])
        // The base unit is the ordinary-user host: no delegation, no capabilities.
        #expect(unit["Delegate"] == nil)
        #expect(unit["AmbientCapabilities"] == nil)
        #expect(unit["WantedBy"] == ["multi-user.target"])
    }

    @Test("the rung 2 drop-in is root with Delegate=yes and restricts nothing the kernel gate needs")
    func rungTwoDropIn() throws {
        let dropIn = Self.assignments(try Self.text("systemd/hydrangead-rung2.conf"))
        #expect(dropIn["User"] == ["root"])
        #expect(dropIn["Delegate"] == ["yes"])
        for restriction in [
            "CapabilityBoundingSet", "PrivateUsers", "RestrictNamespaces", "ProtectControlGroups",
            "SystemCallFilter", "NoNewPrivileges",
        ] {
            #expect(dropIn[restriction] == nil, "the drop-in must not set \(restriction)")
        }
        // The file limit is the base unit's; the drop-in inherits it rather than overriding it.
        #expect(dropIn["LimitNOFILE"] == nil)
    }

    @Test("the packaged configuration decodes and matches the unit's directories and the rung 2 writer")
    func configurations() throws {
        let unit = Self.assignments(try Self.text("systemd/hydrangead.service"))
        let decoder = JSONDecoder()
        let plain = try decoder.decode(
            HydrangeadConfiguration.self, from: Data(try Self.text("config/config.json").utf8))
        #expect(plain.stateDirectory == "/var/lib/" + (unit["StateDirectory"]?.first ?? ""))
        #expect(plain.runtimeDirectory == "/run/" + (unit["RuntimeDirectory"]?.first ?? ""))
        #expect(plain.node.transports.map(\.rawValue) == ["lan"])
        #expect(plain.control.allowedGroups == [unit["Group"]?.first ?? ""])
        #expect(plain.workspaces.writerCgroup == nil)

        let rung2 = try decoder.decode(
            HydrangeadConfiguration.self,
            from: Data(try Self.text("config/config.rung2.json").utf8))
        #expect(rung2.workspaces.writerCgroup == "/system.slice/hydrangead.service")
        #expect(rung2.workspaces.cgroupParent == "/hydrangea.workspaces")
        // The containers' cgroups are outside the writer's subtree.
        #expect(!(rung2.workspaces.cgroupParent + "/").hasPrefix(
            (rung2.workspaces.writerCgroup ?? "") + "/"))
        #expect(rung2.stateDirectory == plain.stateDirectory)
        // The runner image names its kind (node tenancy T2): the default is headless, and a
        // runner is a `cloud` peer.
        #expect(rung2.node.kind == "cloud")
        #expect(rung2.node.kindIsExplicit)
        #expect(plain.node.kind == "headless")
        #expect(!plain.node.kindIsExplicit)
    }

    @Test("the launchd plist parses and agrees with its configuration")
    func launchd() throws {
        let data = try Data(contentsOf: Self.packaging.appendingPathComponent(
            "launchd/xyz.blakeslee.hydrangea.hydrangead.plist"))
        let plist = try #require(
            try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["Label"] as? String == "xyz.blakeslee.hydrangea.hydrangead")
        let arguments = try #require(plist["ProgramArguments"] as? [String])
        #expect(arguments.first == "/usr/local/bin/hydrangead")
        #expect(arguments.dropFirst().first == "--config")
        #expect(arguments.last == "/usr/local/etc/hydrangead/config.json")
        #expect(plist["RunAtLoad"] as? Bool == true)
        for limits in ["SoftResourceLimits", "HardResourceLimits"] {
            let resources = plist[limits] as? [String: Any]
            #expect(resources?["NumberOfFiles"] as? Int == 65536, "\(limits)")
        }

        let configuration = try JSONDecoder().decode(
            HydrangeadConfiguration.self,
            from: Data(try Self.text("launchd/config.json").utf8))
        #expect(plist["WorkingDirectory"] as? String == configuration.stateDirectory)
        #expect(configuration.runtimeDirectory.hasPrefix(configuration.stateDirectory + "/"))
        #expect(configuration.node.transports.map(\.rawValue) == ["lan"])
    }

    @Test("the maintainer scripts create the unit's account and state directory")
    func scripts() throws {
        let postinst = try Self.text("deb/postinst")
        #expect(postinst.contains("user=hydrangead"))
        #expect(postinst.contains("state=/var/lib/hydrangead"))
        #expect(postinst.contains("install -d -o \"$user\" -g \"$user\" -m 0700 \"$state\""))
        for script in ["deb/postinst", "deb/prerm", "deb/postrm", "deb/build.sh"] {
            #expect(
                FileManager.default.isExecutableFile(
                    atPath: Self.packaging.appendingPathComponent(script).path),
                "\(script) must be executable")
        }
        let build = try Self.text("deb/build.sh")
        for recommended in ["crun", "cloud-hypervisor", "virtiofsd", "util-linux"] {
            #expect(build.contains(recommended))
        }
    }

    @Test("two daemons with different state directories and one HOME both verify their persistence")
    func twoDaemonsOneUser() async throws {
        var (first, firstRoot) = HydrangeadDaemonTests.temporaryConfiguration()
        var (second, secondRoot) = HydrangeadDaemonTests.temporaryConfiguration()
        first.hostName = "first"
        second.hostName = "second"
        defer {
            try? FileManager.default.removeItem(atPath: firstRoot)
            try? FileManager.default.removeItem(atPath: secondRoot)
        }
        let one = HydrangeadDaemon(configuration: first)
        let two = HydrangeadDaemon(configuration: second)
        try await one.start()
        try await two.start()
        defer {
            Task {
                await one.stop()
                await two.stop()
            }
        }
        for configuration in [first, second] {
            let client = try await HydrangeadControlClient.connect(
                path: configuration.controlSocketPath, client: "tests")
            defer { client.close() }
            let node = try await client.status().node
            #expect(node.running)
            #expect(node.problems.filter { $0.contains("persistence") }.isEmpty, "\(node.problems)")
        }
        func identity(_ configuration: HydrangeadConfiguration) throws -> Data {
            try Data(contentsOf: configuration.nodeStoreRoot
                .appendingPathComponent("hydrangea/secrets/com.nucleic.host.identity"))
        }
        #expect(try identity(first) != identity(second))
    }
}

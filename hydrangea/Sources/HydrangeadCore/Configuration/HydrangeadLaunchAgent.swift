import Foundation
import HydrangeaCore

#if canImport(Darwin)
import Darwin
#elseif canImport(Musl)
import Musl
#elseif canImport(Glibc)
import Glibc
#endif

/// `hydrangead` as a per-user LaunchAgent on macOS (node tenancy plan §3.11-§3.12, owner decision
/// 7, wave T0): the agent-mode paths, the plist, the configuration `install --user` writes, and the
/// install and uninstall steps.
///
/// Agent mode runs as the user in the `gui/<uid>` domain, so same-uid products reach the control
/// socket without groups. Its paths never touch `NucleicPaths.dataRoot`:
///
///     ~/Library/Application Support/Hydrangea/hydrangead/            state (store, host id)
///     ~/Library/Application Support/Hydrangea/hydrangead/config.json the configuration
///     ~/.hydrangea/run/                                              sockets (short: sun_path is 104 bytes)
///     ~/Library/Logs/hydrangead.log                                  stdout and stderr
///     ~/Library/LaunchAgents/xyz.blakeslee.hydrangea.hydrangead.plist
///
/// launchd does not expand `~`, so the plist carries absolute paths; the packaged reference copy
/// (`packaging/launchd/agent/`) is this renderer's output for the home `__HOME__`.
public struct HydrangeadLaunchAgent: Sendable, Equatable {
    /// The launchd label, shared with the system LaunchDaemon (only one of the two is loaded).
    public static let label = "xyz.blakeslee.hydrangea.hydrangead"
    public static let defaultBinary = "/usr/local/bin/hydrangead"
    /// The home the packaged reference plist is rendered for.
    public static let placeholderHome = "__HOME__"
    /// The descriptor limit of the shipped LaunchDaemon plist and the systemd unit.
    public static let fileLimit = 65_536

    public let home: String
    public let binary: String

    public init(home: String, binary: String = HydrangeadLaunchAgent.defaultBinary) {
        self.home = home.count > 1 && home.hasSuffix("/") ? String(home.dropLast()) : home
        self.binary = binary
    }

    /// The account's home directory, from the password database rather than `HOME`.
    public static var currentHome: String {
        FileManager.default.homeDirectoryForCurrentUser.path
    }

    // MARK: Paths

    public var stateDirectory: String { home + "/Library/Application Support/Hydrangea/hydrangead" }
    public var runtimeDirectory: String { home + "/.hydrangea/run" }
    public var configurationPath: String { stateDirectory + "/config.json" }
    public var logPath: String { home + "/Library/Logs/hydrangead.log" }
    public var launchAgentsDirectory: String { home + "/Library/LaunchAgents" }
    public var plistPath: String { launchAgentsDirectory + "/\(Self.label).plist" }
    /// The host git cap's slots, beside the sockets and the same path the app uses
    /// (`HydrangeaHostGitCap.defaultDirectory`).
    public var gitSlotsDirectory: String { runtimeDirectory + "/git-slots" }

    /// `gui/<uid>`, the domain the agent loads into.
    public static func domain(uid: UInt32) -> String { "gui/\(uid)" }

    // MARK: The configuration

    /// The configuration `install --user` writes when none exists: the agent-mode directories,
    /// the LAN transport on the strict port outside the app's set, and the shared git cap on.
    public func configurationJSON() -> String {
        func quoted(_ value: String) -> String {
            let data = (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8)
            return String(decoding: data, as: UTF8.self).replacingOccurrences(of: "\\/", with: "/")
        }
        return """
            {
              "version": 1,
              "stateDirectory": \(quoted(stateDirectory)),
              "runtimeDirectory": \(quoted(runtimeDirectory)),
              "node": {
                "transports": ["lan"],
                "lanPort": \(HydrangeadConfiguration.Node.darwinDefaultLANPort)
              },
              "git": {
                "hostCap": true,
                "hostCapDirectory": \(quoted(gitSlotsDirectory))
              }
            }

            """
    }

    // MARK: The plist

    /// The LaunchAgent plist, byte-for-byte what the packaged reference holds for `__HOME__`.
    public func plist() -> String {
        func string(_ value: String) -> String { "<string>\(Self.escape(value))</string>" }
        return """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <!--
              hydrangead as a per-user LaunchAgent (node tenancy plan T0, agent mode). `hydrangead install
              --user` writes this to ~/Library/LaunchAgents/\(Self.label).plist with the
              account's home in place of __HOME__ (launchd does not expand ~) and loads it into gui/<uid>.
              See README.md. The system LaunchDaemon beside it is the other mode; load only one.
            -->
            <plist version="1.0">
            <dict>
                <key>Label</key>
                \(string(Self.label))
                <key>ProgramArguments</key>
                <array>
                    \(string(binary))
                    <string>--config</string>
                    \(string(configurationPath))
                </array>
                <key>WorkingDirectory</key>
                \(string(stateDirectory))
                <key>RunAtLoad</key>
                <true/>
                <key>KeepAlive</key>
                <dict>
                    <key>SuccessfulExit</key>
                    <false/>
                </dict>
                <key>ThrottleInterval</key>
                <integer>3</integer>
                <key>ExitTimeOut</key>
                <integer>60</integer>
                <key>ProcessType</key>
                <string>Background</string>
                <key>SoftResourceLimits</key>
                <dict>
                    <key>NumberOfFiles</key>
                    <integer>\(Self.fileLimit)</integer>
                </dict>
                <key>HardResourceLimits</key>
                <dict>
                    <key>NumberOfFiles</key>
                    <integer>\(Self.fileLimit)</integer>
                </dict>
                <key>StandardOutPath</key>
                \(string(logPath))
                <key>StandardErrorPath</key>
                \(string(logPath))
            </dict>
            </plist>

            """
    }

    static func escape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}

// MARK: - install --user / uninstall --user

/// What `hydrangead install` and `hydrangead uninstall` were asked to do.
public struct HydrangeadLaunchAgentCommand: Sendable, Equatable {
    public enum Action: Sendable, Equatable {
        case install
        case uninstall
    }

    public var action: Action
    /// Render the plist (install) or name the steps (uninstall) on stdout, touching nothing.
    public var printOnly = false
    /// Write the files but leave launchd alone.
    public var load = true
    public var binary: String?

    public static let usage = """
        usage: hydrangead install --user [--print] [--no-load] [--binary <path>]
               hydrangead uninstall --user [--print] [--no-load]
          --user      the per-user LaunchAgent (agent mode). The system LaunchDaemon is installed by
                      hand (packaging/launchd/README.md)
          --print     print the plist (install) or the steps (uninstall) and change nothing
          --no-load   write or remove the files without calling launchctl
          --binary    the daemon executable the plist runs (default: this executable)
        """

    public struct UsageError: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// `arguments` are those after the subcommand name.
    public static func parse(action: Action, _ arguments: [String]) throws -> HydrangeadLaunchAgentCommand {
        var command = HydrangeadLaunchAgentCommand(action: action)
        var user = false
        var rest = arguments[...]
        while let argument = rest.popFirst() {
            switch argument {
            case "--user": user = true
            case "--print": command.printOnly = true
            case "--no-load": command.load = false
            case "--binary" where action == .install:
                guard let path = rest.popFirst(), path.hasPrefix("/") else {
                    throw UsageError(description: "--binary needs an absolute path\n\(usage)")
                }
                command.binary = path
            default: throw UsageError(description: "unknown argument \(argument)\n\(usage)")
            }
        }
        guard user else {
            throw UsageError(
                description: "only --user (the per-user LaunchAgent) is supported; the system "
                    + "LaunchDaemon is installed by hand (packaging/launchd/README.md)\n\(usage)")
        }
        return command
    }
}

/// Carries out an install or uninstall for one account. Filesystem work happens here; launchd is
/// reached only through `launchctl`, an injectable runner, so tests never load anything.
public struct HydrangeadLaunchAgentInstaller: Sendable {
    /// Runs `launchctl` with these arguments and returns its exit status.
    public typealias Launchctl = @Sendable ([String]) throws -> Int32

    public let agent: HydrangeadLaunchAgent
    public let uid: UInt32
    public let launchctl: Launchctl

    public init(agent: HydrangeadLaunchAgent, uid: UInt32, launchctl: @escaping Launchctl) {
        self.agent = agent
        self.uid = uid
        self.launchctl = launchctl
    }

    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let description: String
    }

    /// `/bin/launchctl`, for the real command.
    public static let systemLaunchctl: Launchctl = { arguments in
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    private var serviceTarget: String { HydrangeadLaunchAgent.domain(uid: uid) + "/" + HydrangeadLaunchAgent.label }

    /// Create the directories (0700), write the configuration if there is none (never replacing
    /// an operator's), write the plist (0644), and with `load` replace any loaded copy
    /// (`bootout`, whose failure only means none was loaded) and `bootstrap` it. Returns what it
    /// did, one line each.
    public func install(load: Bool) throws -> [String] {
        let fm = FileManager.default
        var done: [String] = []
        for directory in [agent.stateDirectory, agent.runtimeDirectory] {
            try fm.createDirectory(
                atPath: directory, withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory)
        }
        for directory in [agent.launchAgentsDirectory, (agent.logPath as NSString).deletingLastPathComponent] {
            try fm.createDirectory(atPath: directory, withIntermediateDirectories: true)
        }
        if fm.fileExists(atPath: agent.configurationPath) {
            done.append("kept \(agent.configurationPath)")
        } else {
            try Data(agent.configurationJSON().utf8).write(
                to: URL(fileURLWithPath: agent.configurationPath), options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: agent.configurationPath)
            done.append("wrote \(agent.configurationPath)")
        }
        try Data(agent.plist().utf8).write(
            to: URL(fileURLWithPath: agent.plistPath), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: agent.plistPath)
        done.append("wrote \(agent.plistPath)")
        guard load else {
            done.append(
                "not loaded; load with: launchctl bootstrap \(HydrangeadLaunchAgent.domain(uid: uid)) "
                    + "'\(agent.plistPath)'")
            return done
        }
        _ = try? launchctl(["bootout", serviceTarget])
        let status = try launchctl(["bootstrap", HydrangeadLaunchAgent.domain(uid: uid), agent.plistPath])
        guard status == 0 else {
            throw Failure(
                description: "launchctl bootstrap \(HydrangeadLaunchAgent.domain(uid: uid)) "
                    + "\(agent.plistPath) exited \(status)")
        }
        done.append("loaded \(serviceTarget)")
        return done
    }

    /// With `unload`, `bootout` the agent (a failure means it was not loaded), then remove the
    /// plist. The state directory, its configuration and the store are kept: they hold the
    /// node's identity and paired devices.
    public func uninstall(unload: Bool) throws -> [String] {
        var done: [String] = []
        if unload {
            let status = (try? launchctl(["bootout", serviceTarget])) ?? -1
            done.append(status == 0 ? "unloaded \(serviceTarget)" : "\(serviceTarget) was not loaded")
        }
        if FileManager.default.fileExists(atPath: agent.plistPath) {
            try FileManager.default.removeItem(atPath: agent.plistPath)
            done.append("removed \(agent.plistPath)")
        }
        done.append("kept \(agent.stateDirectory) (identity, paired devices, store)")
        return done
    }

    /// What `uninstall --print` lists.
    public func uninstallSteps(unload: Bool) -> [String] {
        (unload ? ["launchctl bootout \(serviceTarget)"] : [])
            + ["rm '\(agent.plistPath)'", "keep '\(agent.stateDirectory)'"]
    }
}

// MARK: - Coexistence report (`--check`)

/// The `coexistence` block of `hydrangead --check` (node tenancy §3.11-§3.12): the mode, the
/// store claim, the LAN port and Bonjour name, the socket paths and the git cap.
public enum HydrangeadCoexistence {
    /// How this daemon is run, as far as its paths and user say.
    public static func mode(
        configuration: HydrangeadConfiguration, home: String = HydrangeadLaunchAgent.currentHome,
        euid: UInt32 = UInt32(geteuid())
    ) -> String {
        #if canImport(Darwin)
        let agent = HydrangeadLaunchAgent(home: home)
        if configuration.stateDirectory == agent.stateDirectory {
            return "agent (LaunchAgent \(HydrangeadLaunchAgent.label) in gui/<uid>, \(agent.plistPath))"
        }
        if euid == 0 || configuration.stateDirectory.hasPrefix("/var/db/") {
            return "daemon (LaunchDaemon \(HydrangeadLaunchAgent.label) in system)"
        }
        return "unmanaged (state \(configuration.stateDirectory); `hydrangead install --user` sets up agent mode)"
        #else
        _ = (home, euid)
        return "service (systemd hydrangead.service, or run by hand)"
        #endif
    }

    /// The report's lines, indented as the rest of `--check`.
    public static func lines(configuration: HydrangeadConfiguration) -> [String] {
        var lines: [String] = []
        lines.append("  mode: \(mode(configuration: configuration))")
        let root = configuration.nodeStoreRoot
        let lockPath = HydrangeaStoreRootLock.lockDirectory(forStoreRoot: root)
            .appendingPathComponent(HydrangeaStoreRootLock.lockFileName).path
        if let claim = HydrangeaStoreRootLock.processClaim(storeRoot: root) {
            lines.append("  store claim: \(lockPath), held by this process (\(claim.holder))")
        } else if let holder = HydrangeaStoreRootLock.readHolder(storeRoot: root) {
            // Read, never taken: a check must not race a starting daemon for the lock.
            lines.append("  store claim: \(lockPath), last claimed by \(holder)")
        } else {
            lines.append("  store claim: \(lockPath), never claimed")
        }
        let port = configuration.lanPort.map { $0 == 0 ? "ephemeral" : "\($0) (strict)" }
            ?? "channel-stable ladder"
        #if canImport(Darwin)
        lines.append("  lan: port \(port), Bonjour \"\(configuration.serviceName)\"")
        #else
        lines.append("  lan: port \(port), no Bonjour on this platform")
        #endif
        let problems = configuration.socketPathProblems
        if problems.isEmpty {
            lines.append("  sockets: within the \(HydrangeadConfiguration.maxSocketPathBytes)-byte sun_path limit")
        } else {
            for problem in problems { lines.append("  sockets: PROBLEM: \(problem)") }
        }
        if let directory = configuration.hostGitCapDirectory {
            lines.append(
                "  git: host cap \(configuration.git.hostCapLimit) shared through \(directory.path), "
                    + "in-process gate \(GitRunner.maxConcurrentSpawns)")
        } else {
            lines.append("  git: in-process gate \(GitRunner.maxConcurrentSpawns) only (git.hostCap off)")
        }
        return lines
    }
}

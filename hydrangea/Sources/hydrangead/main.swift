import Foundation
import HydrangeaProtocol
import HydrangeadControl
import HydrangeadCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// hydrangead: the Hydrangea host daemon (platform plan D1). A thin shell over HydrangeadCore.
//
//   hydrangead [--config <path>]          run until SIGTERM/SIGINT
//   hydrangead --check [--config <path>]  print the host ladder, profile and plugins, then exit
//   hydrangead control <verb> ...         talk to a running daemon over its control socket (v1)
//   hydrangead pair --open | --code <c>   headless pairing over the same socket
//   hydrangead clients [approve|revoke]   the control socket's client registry (node tenancy T1)
//   hydrangead login <provider>           sign a provider in with no browser on this host
//   hydrangead --version

let usage = """
    usage: hydrangead [--config <path>] [--check] [--version]
           hydrangead control [--config <path> | --socket <path>] <verb> [arguments]
           hydrangead pair [--config <path> | --socket <path>] (--open | --code <code>)
           hydrangead clients [--config <path> | --socket <path>] [approve <client> [--rights <r,...>] | revoke <client>]
           hydrangead login [--config <path>] [<provider>]
           hydrangead install --user [--print] [--no-load] [--binary <path>]
           hydrangead uninstall --user [--print] [--no-load]
      --config <path>  the configuration file (default /etc/hydrangead/config.json; absent = defaults)
      --check          print the host ladder, host profile, tool endpoint and plugins, then exit
      --version        print the version and exit
      control          a control-socket client; `hydrangead control` alone lists its verbs
      pair             --open prints a pairing code and waits for a device; --code joins another host
      login            sign a provider's subscription in: prints a consent address to open on any
                       machine, then reads the code or address the browser ends with
      install          --user writes the per-user LaunchAgent and its configuration (macOS) and
                       loads it into gui/<uid>; --print only renders the plist
      uninstall        --user unloads the LaunchAgent and removes its plist, keeping the state
    """

let version = HydrangeadDaemon.version

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("hydrangead: \(message)\n".utf8))
    exit(code)
}

signal(SIGPIPE, SIG_IGN)

if CommandLine.arguments.dropFirst().first == "control" {
    let controlArguments = Array(CommandLine.arguments.dropFirst(2))
    // Top-level tasks run on the main actor, so the main queue must stay free: no semaphore.
    Task {
        exit(await ControlCommand.run(controlArguments))
    }
    dispatchMain()
}

if CommandLine.arguments.dropFirst().first == "pair" {
    let pairArguments = Array(CommandLine.arguments.dropFirst(2))
    Task {
        exit(await PairCommand.run(pairArguments))
    }
    dispatchMain()
}

// `clients`: list, approve and revoke the control socket's clients (node tenancy T1).
if CommandLine.arguments.dropFirst().first == "clients" {
    let clientsArguments = Array(CommandLine.arguments.dropFirst(2))
    Task {
        exit(await ClientsCommand.run(clientsArguments))
    }
    dispatchMain()
}

/// `hydrangead clients ...` over the control socket. The client verbs answer only an approved
/// operator client of the daemon's own user; this command connects under a legacy name, which
/// the daemon's own user is approved under, so run it as that user.
enum ClientsCommand {
    static let usage = """
        usage: hydrangead clients [--config <path> | --socket <path>]
                 list every client with its state, rights and last connection
               hydrangead clients [...] approve <client> [--rights <right,...>] [--team-id <id>]
                 approve a pending or revoked client (by id, or a name one client holds);
                 default rights sessions.own,mesh.dispatch (mesh.view is granted by name)
               hydrangead clients [...] revoke <client>
                 revoke a client: its connections close and its leases are released
          rights: sessions.own sessions.all mesh.view mesh.dispatch runner.admin
                  credentials.status credentials.read pairing.admin operator
        """

    static func run(_ arguments: [String]) async -> Int32 {
        var words = arguments[...]
        var socketPath: String?
        var configPath: String?
        while let first = words.first, first == "--socket" || first == "--config" {
            words = words.dropFirst()
            guard let value = words.popFirst() else { return ControlCommand.failure(usage) }
            if first == "--socket" { socketPath = value } else { configPath = value }
        }
        let request: ControlRequest
        switch words.popFirst() {
        case nil, "list":
            guard words.isEmpty else { return ControlCommand.failure(usage) }
            request = .clients
        case "approve":
            guard let reference = words.popFirst() else { return ControlCommand.failure(usage) }
            var rights: [ControlClientRight]?
            var teamID: String?
            while let option = words.popFirst() {
                guard let value = words.popFirst() else { return ControlCommand.failure(usage) }
                switch option {
                case "--rights":
                    rights = value.split(separator: ",").map {
                        ControlClientRight(rawValue: $0.trimmingCharacters(in: .whitespaces))
                    }
                case "--team-id": teamID = value
                default: return ControlCommand.failure(usage)
                }
            }
            request = .clientApprove(
                ControlClientApprove(clientID: reference, rights: rights, teamID: teamID))
        case "revoke":
            guard let reference = words.popFirst(), words.isEmpty else {
                return ControlCommand.failure(usage)
            }
            request = .clientRevoke(ControlClientRevoke(clientID: reference))
        default:
            return ControlCommand.failure(usage)
        }
        let path: String
        do {
            path = try socketPath ?? resolveConfiguration(configPath).controlSocketPath
        } catch {
            return ControlCommand.failure(String(describing: error))
        }
        do {
            let client = try await HydrangeadControlClient.connect(
                path: path, client: "hydrangead clients", clientVersion: HydrangeadDaemon.version)
            defer { client.close() }
            guard client.welcome.verbs.contains(request.tag) else {
                return ControlCommand.failure(
                    "this daemon (\(client.welcome.daemon)) has no client registry", code: 1)
            }
            switch try await client.send(request) {
            case .error(let error):
                return ControlCommand.failure("\(error.code.rawValue): \(error.message)", code: 1)
            case .clients(let list):
                print(table(list.clients), terminator: "")
            case .clientApproved(let approved):
                print(
                    "approved \(approved.client.name) (\(approved.client.clientID)): "
                        + approved.client.rights.map(\.rawValue).joined(separator: ","))
            case .clientRevoked(let revoked):
                print(
                    (revoked.revoked ? "revoked" : "already revoked")
                        + "; \(revoked.closedConnections) connections closed, "
                        + "\(revoked.releasedLeases) leases released")
            case let other:
                return ControlCommand.failure("unexpected reply \(other.tag)", code: 1)
            }
            return 0
        } catch let error as ControlError {
            return ControlCommand.failure("\(error.code.rawValue): \(error.message)", code: 1)
        } catch {
            return ControlCommand.failure(String(describing: error), code: 1)
        }
    }

    /// One row per client: id, state, uid, open connections, last seen, name, rights.
    static func table(_ clients: [ControlClientInfo]) -> String {
        let when = ISO8601DateFormatter()
        var rows = [["ID", "STATE", "UID", "CONN", "LAST SEEN", "NAME", "RIGHTS"]]
        for client in clients {
            rows.append([
                client.clientID, client.state.rawValue, String(client.uid),
                String(client.connections ?? 0), when.string(from: client.lastSeenAt), client.name,
                client.rights.map(\.rawValue).joined(separator: ","),
            ])
        }
        let widths = (0..<rows[0].count).map { column in rows.map { $0[column].count }.max() ?? 0 }
        return rows.map { row in
            row.enumerated().map { column, cell in
                column == row.count - 1 ? cell : cell.padding(toLength: widths[column], withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }.joined(separator: "\n") + "\n"
    }
}

if CommandLine.arguments.dropFirst().first == "login" {
    let loginArguments = Array(CommandLine.arguments.dropFirst(2))
    Task {
        exit(await LoginCommand.run(loginArguments))
    }
    dispatchMain()
}

// `install --user` / `uninstall --user`: the per-user LaunchAgent (node tenancy T0, agent mode).
if let verb = CommandLine.arguments.dropFirst().first, verb == "install" || verb == "uninstall" {
    let action: HydrangeadLaunchAgentCommand.Action = verb == "install" ? .install : .uninstall
    let command: HydrangeadLaunchAgentCommand
    do {
        command = try HydrangeadLaunchAgentCommand.parse(
            action: action, Array(CommandLine.arguments.dropFirst(2)))
    } catch {
        fail(String(describing: error))
    }
    // The plist runs this executable unless told otherwise.
    let binary = command.binary
        ?? Bundle.main.executableURL?.resolvingSymlinksInPath().path
        ?? HydrangeadLaunchAgent.defaultBinary
    let agent = HydrangeadLaunchAgent(home: HydrangeadLaunchAgent.currentHome, binary: binary)
    let installer = HydrangeadLaunchAgentInstaller(
        agent: agent, uid: UInt32(getuid()), launchctl: HydrangeadLaunchAgentInstaller.systemLaunchctl)
    if command.printOnly {
        switch action {
        case .install: print(agent.plist(), terminator: "")
        case .uninstall: print(installer.uninstallSteps(unload: command.load).joined(separator: "\n"))
        }
        exit(0)
    }
    #if canImport(Darwin)
    do {
        let done = action == .install
            ? try installer.install(load: command.load)
            : try installer.uninstall(unload: command.load)
        print(done.joined(separator: "\n"))
        exit(0)
    } catch {
        fail(String(describing: error), code: 1)
    }
    #else
    fail(
        "\(verb) --user sets up a macOS LaunchAgent; on Linux use the systemd unit "
            + "(packaging/systemd). `\(verb) --user --print` still renders it.", code: 1)
    #endif
}

var configPath: String?
var checkOnly = false
var arguments = CommandLine.arguments.dropFirst()
while let argument = arguments.popFirst() {
    switch argument {
    case "--config":
        guard let path = arguments.popFirst() else { fail("--config needs a path\n\(usage)") }
        configPath = path
    case "--check": checkOnly = true
    case "--version":
        print(version)
        exit(0)
    case "-h", "--help":
        print(usage)
        exit(0)
    default: fail("unknown argument \(argument)\n\(usage)")
    }
}

let configuration: HydrangeadConfiguration
let resolvedPath: String?
do {
    configuration = try resolveConfiguration(configPath)
    resolvedPath =
        configPath
        ?? (FileManager.default.fileExists(atPath: defaultConfigurationPath)
            ? defaultConfigurationPath : nil)
} catch {
    fail(String(describing: error))
}

let daemon = HydrangeadDaemon(configuration: configuration, configurationPath: resolvedPath)

if checkOnly {
    // Top-level tasks run on the main actor, so the main queue must stay free: no semaphore.
    Task {
        FileHandle.standardOutput.write(Data(await daemon.check().rendered().utf8))
        exit(0)
    }
    dispatchMain()
}

// systemd hands a service 1024 soft descriptors and launchd 256; a host with many leases, mesh
// peers and watched trees needs far more, so raise the soft limit (never the hard one) before
// anything opens.
FileDescriptorLimit.raiseSoftLimit { FileHandle.standardError.write(Data("hydrangead: \($0)\n".utf8)) }

signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let stopSources = [SIGTERM, SIGINT].map { DispatchSource.makeSignalSource(signal: $0, queue: .main) }
for source in stopSources {
    source.setEventHandler {
        Task {
            await daemon.stop()
            FileHandle.standardError.write(Data("hydrangead: stopped\n".utf8))
            exit(0)
        }
    }
    source.resume()
}

Task {
    do {
        try await daemon.start()
        // Unbuffered, so a supervisor tailing stdout sees readiness at once.
        FileHandle.standardOutput.write(
            Data(
                ("hydrangead: running; tool endpoint \(configuration.toolSocketPath), control "
                    + configuration.controlSocketPath + "\n").utf8))
    } catch {
        fail("failed to start: \(error)", code: 1)
    }
}

dispatchMain()

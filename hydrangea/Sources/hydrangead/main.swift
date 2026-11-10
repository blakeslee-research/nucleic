import Foundation
import HydrangeaProtocol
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
//   hydrangead login <provider>           sign a provider in with no browser on this host
//   hydrangead --version

let usage = """
    usage: hydrangead [--config <path>] [--check] [--version]
           hydrangead control [--config <path> | --socket <path>] <verb> [arguments]
           hydrangead pair [--config <path> | --socket <path>] (--open | --code <code>)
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

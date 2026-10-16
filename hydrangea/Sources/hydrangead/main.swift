import Foundation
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
//   hydrangead --version

let usage = """
    usage: hydrangead [--config <path>] [--check] [--version]
      --config <path>  the configuration file (default /etc/hydrangead/config.json; absent = defaults)
      --check          print the host ladder, host profile, tool endpoint and plugins, then exit
      --version        print the version and exit
    """

let version = "hydrangead 0.1.0 (D1 slice 1, shell-only)"

func fail(_ message: String, code: Int32 = 2) -> Never {
    FileHandle.standardError.write(Data("hydrangead: \(message)\n".utf8))
    exit(code)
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

let defaultPath = "/etc/hydrangead/config.json"
let configuration: HydrangeadConfiguration
let resolvedPath: String?
do {
    if let configPath {
        configuration = try HydrangeadConfiguration.load(from: configPath)
        resolvedPath = configPath
    } else if FileManager.default.fileExists(atPath: defaultPath) {
        configuration = try HydrangeadConfiguration.load(from: defaultPath)
        resolvedPath = defaultPath
    } else {
        configuration = HydrangeadConfiguration()
        resolvedPath = nil
    }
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

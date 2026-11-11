import Foundation
import HydrangeadControl
import HydrangeadCore
import HydrangeaProtocol
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// `hydrangead pair --open` and `hydrangead pair --code <code>`: headless pairing over the control
// protocol v1 verbs (`pairingOpen`, `pairingRequests`, `pairingRespond`, `pairingJoin`). The
// verbs were already reachable as `hydrangead control pair ...`; these two commands are the
// operator-facing shape, with the pairing code printed on stdout so a script can capture it.

let pairUsage = """
    usage: hydrangead pair [--config <path> | --socket <path>] --open [--no-wait] [--timeout <seconds>]
           hydrangead pair [--config <path> | --socket <path>] --code <code> [--request <grants>]
      --open      open a pairing window, print its code, and wait for a device to ask to join;
                   each request is shown with its authenticated key and approved or declined
                   at the terminal (anything but y declines)
      --no-wait    print the code and leave the window open (answer with `hydrangead control pair
                   requests` / `accept` / `decline`)
      --timeout    stop waiting after this many seconds (default 300) and close the window
      --code       join the mesh of another host from the code its `pair --open` printed
      --request    with --code: join as a guest and ask for these grants, comma-separated
                   (mesh.view, mesh.dispatch, mesh.runner, credentials.receive); the host
                   must support guests, and refuses the pairing otherwise
    """

/// Set from the SIGINT handler; the wait loop closes the window when it sees it.
private let pairInterrupted = PairFlag()

private final class PairFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}

enum PairCommand {
    struct Options: Equatable {
        enum Mode: Equatable {
            case open(wait: Bool, timeout: TimeInterval)
            case join(code: String, requestedGrants: [DeviceGrant])
        }
        var socketPath: String?
        var configPath: String?
        var mode: Mode
    }

    /// The options in `arguments`, or the reason they are not valid.
    static func parse(_ arguments: [String]) -> Result<Options, PairParseError> {
        var arguments = arguments[...]
        var socketPath: String?
        var configPath: String?
        var open = false
        var wait = true
        var timeout: TimeInterval = 300
        var code: String?
        var requestedGrants: [DeviceGrant]?
        while let argument = arguments.popFirst() {
            switch argument {
            case "--socket":
                guard let value = arguments.popFirst() else { return .failure(.init("--socket needs a path")) }
                socketPath = value
            case "--config":
                guard let value = arguments.popFirst() else { return .failure(.init("--config needs a path")) }
                configPath = value
            case "--open": open = true
            case "--no-wait": wait = false
            case "--timeout":
                guard let value = arguments.popFirst(), let seconds = TimeInterval(value), seconds > 0
                else { return .failure(.init("--timeout needs a number of seconds")) }
                timeout = seconds
            case "--code":
                guard let value = arguments.popFirst(), !value.isEmpty else {
                    return .failure(.init("--code needs the pairing code"))
                }
                code = value
            case "--request":
                guard let value = arguments.popFirst() else {
                    return .failure(.init("--request needs a comma-separated list of grants"))
                }
                switch HydrangeadGrantList.parse(value) {
                case .success(let grants): requestedGrants = grants
                case .failure(let invalid): return .failure(.init(invalid.message))
                }
            default: return .failure(.init("unknown argument \(argument)"))
            }
        }
        if requestedGrants != nil, code == nil {
            return .failure(.init("--request goes with --code <code>"))
        }
        switch (open, code) {
        case (true, nil):
            return .success(Options(
                socketPath: socketPath, configPath: configPath,
                mode: .open(wait: wait, timeout: timeout)))
        case (false, let code?):
            return .success(Options(
                socketPath: socketPath, configPath: configPath,
                mode: .join(code: code, requestedGrants: requestedGrants ?? [])))
        case (true, _?): return .failure(.init("--open and --code are different commands"))
        case (false, nil): return .failure(.init("say --open or --code <code>"))
        }
    }

    static func run(_ arguments: [String]) async -> Int32 {
        let options: Options
        switch parse(arguments) {
        case .success(let parsed): options = parsed
        case .failure(let error): return ControlCommand.failure("\(error.message)\n\(pairUsage)")
        }
        let path: String
        if let socketPath = options.socketPath {
            path = socketPath
        } else {
            do {
                path = try resolveConfiguration(options.configPath).controlSocketPath
            } catch {
                return ControlCommand.failure(String(describing: error))
            }
        }
        do {
            let client = try await HydrangeadControlClient.connect(path: path, client: "hydrangead pair")
            defer { client.close() }
            switch options.mode {
            case .join(let code, let grants):
                return try await join(client, code: code, requestedGrants: grants)
            case .open(let wait, let timeout): return try await open(client, wait: wait, timeout: timeout)
            }
        } catch let error as ControlError {
            return ControlCommand.failure("\(error.code.rawValue): \(error.message)", code: 1)
        } catch {
            return ControlCommand.failure(String(describing: error), code: 1)
        }
    }

    private static func join(
        _ client: HydrangeadControlClient, code: String, requestedGrants: [DeviceGrant]
    ) async throws -> Int32 {
        let peer: ControlMeshPeer
        if requestedGrants.isEmpty {
            peer = try await client.joinMesh(code: code)
        } else {
            // `joinMesh(code:)` sends no grants; the verb itself carries them.
            let reply = try await client.send(
                .pairingJoin(ControlPairingJoin(code: code, requestedGrants: requestedGrants)))
            switch reply {
            case .pairingJoined(let joined): peer = joined.peer
            case .error(let error): throw error
            default: throw ControlError(code: .malformed, message: "unexpected reply \(reply.tag)")
            }
        }
        let suffix = requestedGrants.isEmpty
            ? "" : ", guest with \(requestedGrants.map(\.rawValue).joined(separator: ", "))"
        print("paired with \(peer.label) (\(peer.deviceID)), \(peer.kind.rawValue)\(suffix)")
        return 0
    }

    private static func open(
        _ client: HydrangeadControlClient, wait: Bool, timeout: TimeInterval
    ) async throws -> Int32 {
        let window = try await client.openPairingWindow()
        // The code alone on stdout, so `code=$(hydrangead pair --open --no-wait)` works.
        // Written unbuffered: stdout is a pipe or a file under a script, and `print` would hold
        // the code until exit while the command waits for the device.
        FileHandle.standardOutput.write(Data((window.code + "\n").utf8))
        guard wait else {
            note("pairing window \(window.windowID) is open; close it with `hydrangead control pair close \(window.windowID)`")
            return 0
        }
        note("pairing window \(window.windowID) is open; give the code to the device that joins (Ctrl-C closes the window)")
        signal(SIGINT, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        source.setEventHandler { pairInterrupted.set() }
        source.resume()
        defer { source.cancel() }

        let before = Set(try await client.pairedDevices().map(\.deviceID))
        let deadline = Date().addingTimeInterval(timeout)
        var seen = Set<String>()
        var outcome: Int32 = 1
        waiting: while !pairInterrupted.isSet, Date() < deadline {
            for request in try await client.pairingRequests() where seen.insert(request.requestID).inserted {
                guard let approve = ask(request) else { continue }
                _ = try await client.respondToPairing(request.requestID, approve: approve)
                if approve { note("approved \(request.label)") } else { note("declined \(request.label)") }
            }
            let joined = try await client.pairedDevices().filter { !before.contains($0.deviceID) }
            if let device = joined.first {
                print("paired with \(device.label) (\(device.deviceID)), \(device.kind.rawValue), scope \(device.scope.rawValue)")
                outcome = 0
                break waiting
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        if outcome != 0 { note(pairInterrupted.isSet ? "interrupted" : "timed out") }
        _ = try? await client.closePairingWindow(window.windowID)
        return outcome
    }

    /// Shows a join request and reads the answer. With no terminal there is nobody to ask: the
    /// request stays pending (it expires at its own deadline) and the operator is told how to
    /// answer it from another shell.
    private static func ask(_ request: ControlPairingRequest) -> Bool? {
        note(
            "pairing request \(request.requestID): \(request.label) (device \(request.deviceID)), "
                + "key \(request.staticPublicKey ?? "unknown")")
        guard isatty(STDIN_FILENO) != 0 else {
            note("no terminal to ask on; answer with `hydrangead control pair accept \(request.requestID)` or `decline`")
            return nil
        }
        FileHandle.standardError.write(Data("approve? [y/N] ".utf8))
        let answer = (readLine() ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return answer == "y" || answer == "yes"
    }

    private static func note(_ message: String) {
        FileHandle.standardError.write(Data("hydrangead: \(message)\n".utf8))
    }
}

struct PairParseError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

import Foundation
import HydrangeadCore
#if canImport(Glibc)
import Glibc
#elseif canImport(Darwin)
import Darwin
#endif

// `hydrangead login <provider>`: sign a provider's subscription in on a host with no browser (D1
// slice 5b). The command prints the consent address; the person opens it on any machine with a
// browser, signs in, and pastes back what the browser got (the code the provider's page shows, or
// the whole address the browser was sent to). The daemon needs no listener and no running process
// for this: the login is written to the credential store, where the daemon (running or started
// later) refreshes and serves it. This is a local command by design; there is no control-protocol
// verb for it, because the secret it handles should not cross a socket a group may reach.

let loginUsage = """
    usage: hydrangead login [--config <path>] [--port <port>] [--paste <value>] <provider>
           hydrangead login [--config <path>]
      <provider>       the provider to sign in (the plugin's name); with none, list the providers
                       and the state of each login
      --config <path>  the configuration file (default /etc/hydrangead/config.json)
      --port <port>    the loopback port a provider that accepts any port is sent to (default:
                       a random high one). Nothing listens there; the address is what you copy
      --paste <value>  the code or address, instead of reading it from standard input after the
                       address is printed
    The login is stored with the daemon's secrets, so run the command as the daemon's account
    (for the package: sudo -u hydrangead hydrangead login <provider>).
    """

enum LoginCommand {
    struct Options: Equatable {
        var configPath: String?
        var provider: String?
        var port: UInt16?
        var paste: String?
    }

    struct ParseError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static func parse(_ arguments: [String]) -> Result<Options, ParseError> {
        var arguments = arguments[...]
        var options = Options()
        while let argument = arguments.popFirst() {
            switch argument {
            case "--config":
                guard let value = arguments.popFirst() else { return .failure(.init("--config needs a path")) }
                options.configPath = value
            case "--port":
                guard let value = arguments.popFirst(), let port = UInt16(value), port > 0 else {
                    return .failure(.init("--port needs a port number"))
                }
                options.port = port
            case "--paste":
                guard let value = arguments.popFirst() else {
                    return .failure(.init("--paste needs the code or address"))
                }
                options.paste = value
            case "-h", "--help": return .failure(.init(""))
            default:
                guard !argument.hasPrefix("-"), options.provider == nil else {
                    return .failure(.init("unknown argument \(argument)"))
                }
                options.provider = argument
            }
        }
        if options.provider == nil, options.paste != nil || options.port != nil {
            return .failure(.init("--paste and --port need a provider"))
        }
        return .success(options)
    }

    static func run(_ arguments: [String]) async -> Int32 {
        let options: Options
        switch parse(arguments) {
        case .success(let parsed): options = parsed
        case .failure(let error):
            if error.message.isEmpty {
                print(loginUsage)
                return 0
            }
            return fail("\(error.message)\n\(loginUsage)")
        }
        let configuration: HydrangeadConfiguration
        do {
            configuration = try resolveConfiguration(options.configPath)
        } catch {
            return fail(String(describing: error), code: 1)
        }
        let providers = HydrangeadLoginProvider.linked
        guard let name = options.provider else {
            print("providers:")
            for line in HydrangeadCredentialReport.read(configuration: configuration, providers: providers).logins {
                print("  \(line.name): \(line.summary)")
            }
            return 0
        }
        guard let provider = providers.first(where: { $0.name == name }) else {
            return fail(
                "no provider named \(name); the providers are \(providers.map(\.name).joined(separator: ", "))")
        }

        let store = configuration.credentialStore
        do {
            try store.prepare()
        } catch {
            return fail(
                "\(error)\nrun the command as the daemon's account (for the package: sudo -u hydrangead hydrangead login \(name))",
                code: 1)
        }
        let login = HydrangeadLogin(store: store, transport: configuration.loginTransport)
        let attempt = login.begin(provider: provider, redirectPort: options.port)

        var text = "hydrangead: signing in to \(name)\n"
        text += "Open this address in a browser on any machine and sign in:\n\n"
        text += "  \(attempt.authorizationURL.absoluteString)\n\n"
        switch attempt.paste {
        case .code:
            text += "When you approve, the page shows a code. Paste it here.\n"
        case .redirectAddress(let redirect):
            text += "When you approve, the browser is sent to \(redirect), which will not load\n"
            text += "on this host. Copy the whole address from the browser's address bar and paste it here.\n"
        }
        write(text)

        var pasted = options.paste
        if pasted == nil {
            write("paste> ")
            pasted = readLine(strippingNewline: true)
        }
        guard let pasted, !pasted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return fail("nothing was pasted; the sign-in was not completed", code: 1)
        }
        do {
            try await login.complete(attempt, pasted: pasted)
        } catch {
            return fail("login \(name): \(error)", code: 1)
        }
        write(
            "hydrangead: signed in to \(name); the login is stored at "
                + "\(store.credentialURL(provider.kind).path) and is refreshed by the daemon\n")
        return 0
    }

    private static func write(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }

    private static func fail(_ message: String, code: Int32 = 2) -> Int32 {
        FileHandle.standardError.write(Data("hydrangead: \(message)\n".utf8))
        return code
    }
}

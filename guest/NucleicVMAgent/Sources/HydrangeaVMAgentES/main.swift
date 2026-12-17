import Foundation
import VMAgentCore
import VMAgentESService

// HydrangeaVMAgentES — the macOS guest's Endpoint Security client (platform plan C4;
// hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §6; docs/MACOS_VM_NATIVE_AGENT.md §15).
//
// A root launch daemon (`/Library/LaunchDaemons/xyz.blakeslee.hydrangea.vmagent.es.plist`) whose
// executable sits in its own signed bundle, `HydrangeaVMAgentES.app`, nested in the agent app at
// `Contents/Helpers/`. The bundle carries the provisioning profile that authorizes the restricted
// `com.apple.developer.endpoint-security.client` entitlement. It is a daemon rather than a system
// extension because the default base-build policy lane (Lane B, transient SIP-off TCC.db writes)
// cannot approve a system extension, while a daemon needs only the Full Disk Access row that lane
// already writes.
//
// It records the process and file-write notifications of the agent's own work and vends them over
// the XPC Mach service `AgentWire.EndpointSecurity.machServiceName`, which accepts only the agent's
// signature. The agent turns them into the `es-events` op the host polls. Notify-only: it never
// blocks or denies anything in the guest.

func daemonLog(_ message: String) {
    FileHandle.standardError.write(Data("[HydrangeaVMAgentES] \(message)\n".utf8))
}

signal(SIGPIPE, SIG_IGN)

let info = Bundle.main.infoDictionary ?? [:]
let extensionID = Bundle.main.bundleIdentifier ?? AgentWire.EndpointSecurity.clientBundleIdentifier
let extensionVersion = info["CFBundleShortVersionString"] as? String

/// The agent's executable: its children are the work this daemon records. The daemon sits inside the
/// agent app (`<agent>.app/Contents/Helpers/<daemon>.app`), so the agent is found relative to it; the
/// installed path is the fallback.
let agentExecutable: String = {
    let helpers = Bundle.main.bundleURL.deletingLastPathComponent()
    let agentApp = helpers.deletingLastPathComponent().deletingLastPathComponent()
    let candidate = agentApp.appendingPathComponent("Contents/MacOS/HydrangeaVMAgent").path
    if agentApp.pathExtension == "app", FileManager.default.isExecutableFile(atPath: candidate) {
        return candidate
    }
    return "/Applications/HydrangeaVMAgent.app/Contents/MacOS/HydrangeaVMAgent"
}()

daemonLog("starting \(extensionID) \(extensionVersion ?? "?") for \(agentExecutable)")

let feed = ESFeed(
    extensionID: extensionID, extensionVersion: extensionVersion, agentExecutables: [agentExecutable])

final class Service: NSObject, ESServiceProtocol {
    let feed: ESFeed
    init(feed: ESFeed) { self.feed = feed }

    func status(withReply reply: @escaping (Data) -> Void) {
        reply((try? JSONSerialization.data(withJSONObject: feed.status.object)) ?? Data())
    }

    func drain(afterSeq: UInt64, maxBytes: Int, withReply reply: @escaping (Data) -> Void) {
        let bounded = min(max(1, maxBytes), AgentWire.EndpointSecurity.maxMaxBytes)
        let body = feed.drain(afterSeq: afterSeq, maxBytes: bounded)
        reply((try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }
}

final class Listener: NSObject, NSXPCListenerDelegate {
    let service: Service
    let clientRequirement: String
    init(service: Service, clientRequirement: String) {
        self.service = service
        self.clientRequirement = clientRequirement
    }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        // Only the agent may drain: the requirement is checked on every message the peer sends.
        connection.setCodeSigningRequirement(clientRequirement)
        connection.exportedInterface = NSXPCInterface(with: ESServiceProtocol.self)
        connection.exportedObject = service
        connection.resume()
        return true
    }
}

// The service comes up before the client, so the agent can always learn WHY there are no events.
let listenerDelegate = Listener(
    service: Service(feed: feed),
    clientRequirement: ESServicePolicy.requirement(
        identifier: ESServicePolicy.agentIdentifier, teamID: currentProcessTeamID()))
let listener = NSXPCListener(machServiceName: AgentWire.EndpointSecurity.machServiceName)
listener.delegate = listenerDelegate
listener.resume()

feed.start()
dispatchMain()

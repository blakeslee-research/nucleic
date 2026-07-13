import Foundation
import NucleicPowerProtocol
import ServiceManagement

enum PowerHelperState: Equatable {
    case notRegistered
    case requiresApproval
    case enabled
    case notFound
    case failed(String)
}

enum PowerHelperError: LocalizedError {
    case unavailable
    case connection(String)
    case remote(Error)

    var errorDescription: String? {
        switch self {
        case .unavailable:
            "In System Settings, go to General > Login Items & Extensions, then turn on "
                + "Nucleic under Allow in the Background."
        case .connection(let detail):
            "Could not connect to Nucleic's power helper: \(detail)"
        case .remote(let error):
            error.localizedDescription
        }
    }
}

private final class XPCReplyGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func once(_ body: @Sendable () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !resumed else { return }
        resumed = true
        body()
    }
}

@MainActor
final class PowerHelperClient {
    static let shared = PowerHelperClient()

    private let service = SMAppService.daemon(
        plistName: NucleicPowerHelperConstants.plistName)
    private var connection: NSXPCConnection?
    var connectionLost: (() -> Void)?

    private init() {}

    var state: PowerHelperState {
        switch service.status {
        case .notRegistered: .notRegistered
        case .requiresApproval: .requiresApproval
        case .enabled: .enabled
        case .notFound: .notFound
        @unknown default: .notFound
        }
    }

    @discardableResult
    func registerIfNeeded() -> PowerHelperState {
        guard service.status == .notRegistered else { return state }
        do {
            try service.register()
            return state
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func openApprovalSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setFullWakeActive(_ active: Bool) async throws {
        guard service.status == .enabled else { throw PowerHelperError.unavailable }
        let connection = connection ?? makeConnection()
        self.connection = connection

        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<Void, Error>) in
            let gate = XPCReplyGate()
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in
                gate.once { continuation.resume(throwing: PowerHelperError.connection(
                    error.localizedDescription)) }
            }
            guard let helper = proxy as? NucleicPowerHelperProtocol else {
                gate.once { continuation.resume(throwing:
                    PowerHelperError.connection("invalid XPC proxy")) }
                return
            }
            helper.setFullWakeActive(active) { error in
                gate.once {
                    if let error {
                        continuation.resume(throwing: PowerHelperError.remote(error))
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func makeConnection() -> NSXPCConnection {
        let connection = NSXPCConnection(
            machServiceName: NucleicPowerHelperConstants.serviceName,
            options: .privileged)
        connection.remoteObjectInterface = NSXPCInterface(
            with: NucleicPowerHelperProtocol.self)
        connection.invalidationHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.connectionLost?()
            }
        }
        connection.interruptionHandler = { [weak self] in
            Task { @MainActor in
                self?.connection = nil
                self?.connectionLost?()
            }
        }
        connection.resume()
        return connection
    }
}

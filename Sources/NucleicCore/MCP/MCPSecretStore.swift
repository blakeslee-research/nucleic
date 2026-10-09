import Foundation
import HydrangeaMesh

public protocol MCPSecretResolving: Sendable {
    func get(_ ref: MCPSecretRef) throws -> String?
    func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String]
}

public enum MCPSecretStoreError: Error, Sendable, Equatable {
    case readFailed(String)
    case writeFailed(String)
    case removeFailed(String)
    case invalidUTF8(String)
    case missingSecret(String)
}

public struct MCPSecretStore: MCPSecretResolving, Sendable {
    public static let service = "nucleic.mcp"

    private let store: any VerifiedSecretStore

    public init(store: any VerifiedSecretStore = SecretStores.default) {
        self.store = store
    }

    public func set(_ value: String, for ref: MCPSecretRef) throws {
        switch store.writeSecret(
            service: Self.service, account: ref.id, data: Data(value.utf8))
        {
        case .success:
            return
        case .failure(let failure):
            throw MCPSecretStoreError.writeFailed(failure.message)
        }
    }

    public func get(_ ref: MCPSecretRef) throws -> String? {
        switch store.readSecret(service: Self.service, account: ref.id) {
        case .present(let data):
            guard let value = String(data: data, encoding: .utf8) else {
                throw MCPSecretStoreError.invalidUTF8(ref.id)
            }
            return value
        case .absent:
            return nil
        case .failure(let failure):
            throw MCPSecretStoreError.readFailed(failure.message)
        }
    }

    public func remove(_ ref: MCPSecretRef) throws {
        switch store.removeSecret(service: Self.service, account: ref.id) {
        case .success:
            return
        case .failure(let failure):
            throw MCPSecretStoreError.removeFailed(failure.message)
        }
    }

    public func resolve(_ env: [String: MCPEnvValue]) throws -> [String: String] {
        try env.reduce(into: [:]) { result, pair in
            switch pair.value {
            case .literal(let value):
                result[pair.key] = value
            case .secret(let ref):
                guard let value = try get(ref) else {
                    throw MCPSecretStoreError.missingSecret(ref.id)
                }
                result[pair.key] = value
            }
        }
    }
}

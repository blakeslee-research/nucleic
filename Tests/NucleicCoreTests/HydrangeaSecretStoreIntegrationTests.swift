#if canImport(Security)
import Foundation
import Testing

@testable import HydrangeaMesh
@testable import NucleicCore

@Suite("Hydrangea real Keychain secret store")
struct HydrangeaSecretStoreIntegrationTests {
    @Test("status-bearing Keychain round trip distinguishes absence and verifies removal")
    func keychainRoundTrip() {
        let store = KeychainSecretStore()
        let service = "com.nucleic.tests.hydrangea.\(UUID().uuidString)"
        let account = HostIdentityStore.account
        let value = Data("keychain-integration-sentinel".utf8)
        defer { _ = store.removeSecret(service: service, account: account) }

        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.readSecret(service: service, account: account) == .absent)
        #expect(store.writeSecret(
            service: service, account: account, data: value) == .success)
        #expect(store.readSecret(
            service: service, account: account) == .present(value))
        #expect(store.removeSecret(service: service, account: account) == .success)
        #expect(store.readSecret(service: service, account: account) == .absent)
    }
}
#endif

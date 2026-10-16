import Foundation
import HydrangeaWorkspaces
import Testing

/// The base-image port's value types (C1 M2).
@Suite("macOS base port")
struct MacOSBasePortTests {
    /// The port's credentials are the engine's `VMGuestCredentials`: one type, both fields.
    @Test func baseCredentialsAreTheEnginesCredentials() {
        let port: MacOSBaseGuestCredentials = MacOSBaseGuestCredentials(user: "agent", password: "pw")
        let engine: VMGuestCredentials = port
        #expect(engine.user == "agent")
        #expect(engine.password == "pw")
        #expect(MacOSBaseGuestCredentials(user: "agent").password == nil)
        #expect(MacOSBaseGuestCredentials.self == VMGuestCredentials.self)
    }

    /// A maintenance engine without a streaming exec refuses it rather than dropping the input.
    @Test func streamingMaintenanceDefaultsToUnsupported() async {
        struct Engine: VMBaseMaintenance {
            func bootMaintenance(_ request: VMMaintenanceBoot) async throws -> VMMaintenanceHandle {
                VMMaintenanceHandle(label: request.label, guestOS: request.guestOS)
            }
            func awaitMaintenanceReady(_ handle: VMMaintenanceHandle, timeout: TimeInterval) {}
            func runMaintenance(
                _ handle: VMMaintenanceHandle, command: String, workdir: String?,
                env: [String: String]
            ) async throws -> (exitCode: Int32, stdout: String, stderr: String) { (0, "", "") }
            func shutdownMaintenance(_ handle: VMMaintenanceHandle) async {}
            func stopMaintenance(_ handle: VMMaintenanceHandle) async {}
        }
        let handle = VMMaintenanceHandle(label: "copy", guestOS: .macOS)
        await #expect(throws: VMMaintenanceError.unsupported("streaming stdin into \"copy\"")) {
            _ = try await Engine().runMaintenance(
                handle, command: "cat", workdir: nil, env: [:], stdin: { Data() }, stdinTimeout: 1)
        }
    }
}

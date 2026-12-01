import Foundation
import HydrangeaProtocol

// How a broker reaches an executor's host (plan §3.4 "Executor-facing contract" step 5, §6.2.4 P4).
//
// P4 owns the protocol so the broker (P3) and the registry share one seam. The registry answers it for executors on
// this device (`VaultExecutorRegistry` conforms, in its own file); P6 implements it for another host over the SDK live
// view `org.hydrangea.vault.fill`. A message is `VaultFillInput` and its answer is `VaultFillOutput`, the same values
// either way, so the broker's checks are the same for a local and a remote executor.
//
// Nothing here carries a secret in the clear: a `fill` input holds a `SealedCredentialBox` sealed to the executor's own
// key, and a transport never opens, decodes or logs it.

package protocol VaultExecutorTransport: Sendable {
    /// The executor records `hostDeviceID` serves (for a workspace, when given), as that host signed them. Empty when
    /// the host serves none, cannot be reached, or does not answer; the broker treats an empty list as
    /// `executorUnreachable` for that host. The broker still verifies and admits every record (table X).
    func executors(on hostDeviceID: String, workspaceID: String?) async -> [VaultExecutorRecord]

    /// Sends one message to the executor host and returns its answer. nil when there is none: the host cannot be
    /// reached, the view is closed, the answer did not arrive, or the message has no answer (`cancel`). A `fill` that
    /// returns nil released a secret the broker cannot show was set: the broker counts it as `executorFailed`.
    func send(_ input: VaultFillInput, to hostDeviceID: String) async -> VaultFillOutput?

    /// The device that hosts the executors serving `workspaceID`; nil when no host is known (`executorUnreachable`).
    func hostFor(workspaceID: String) async -> String?
}

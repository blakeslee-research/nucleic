import Foundation
import IOKit.pwr_mgt
import NucleicCore
import Observation

/// Smart Sleep has two power tiers:
/// - Enabled with no local turn: `PreventSystemSleep` lets macOS use Dark Wake, keeping mesh
///   maintenance possible without holding the machine in a full user wake.
/// - A local turn in flight: the root helper leases `pmset disablesleep 1` (the lid-close
///   override) while a normal idle-sleep assertion keeps the CPU fully available to the agent.
///
@MainActor
@Observable
final class SleepBlocker {
    static let shared = SleepBlocker()
    private init() {
        PowerHelperClient.shared.connectionLost = { [weak self] in
            self?.helperConnectionLost()
        }
    }

    private static let preventSystemSleep = "PreventSystemSleep" as CFString
    private static let noAssertion = IOPMAssertionID(0)
    static let enabledKey = "nucleic.power.blockSleep"
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    private var darkWakeAssertionID = noAssertion
    private var fullWakeActivityAssertionID = noAssertion
    private var idleSleepActivity: NSObjectProtocol?
    private var localTurnCount = 0
    private var desiredFullWake = false
    private var appliedFullWake = false
    private var helperReconcileTask: Task<Void, Never>?

    private(set) var helperState: PowerHelperState = .notRegistered
    private(set) var lastError: String?

    var requiresHelperApproval: Bool {
        helperState == .requiresApproval || helperState == .notRegistered
    }

    func setEnabled(_ enabled: Bool) {
        if enabled {
            beginDarkWakeAssertion()
            helperState = PowerHelperClient.shared.registerIfNeeded()
            if case .failed(let detail) = helperState {
                lastError = "Could not register Nucleic's background helper: \(detail)"
            }
        } else {
            endDarkWakeAssertion()
        }
        reconcileLocalTier(enabled: enabled)
    }

    func updateLocalTurnCount(_ count: Int) {
        localTurnCount = max(0, count)
        reconcileLocalTier(enabled: Self.isEnabled)
    }

    func applyStoredSetting() {
        setEnabled(Self.isEnabled)
    }

    func openHelperApprovalSettings() {
        PowerHelperClient.shared.openApprovalSettings()
    }

    private func beginDarkWakeAssertion() {
        guard darkWakeAssertionID == Self.noAssertion else { return }
        var assertionID = Self.noAssertion
        let result = IOPMAssertionCreateWithName(
            Self.preventSystemSleep,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            "Smart Sleep is on in Nucleic Settings" as CFString,
            &assertionID)
        if result == kIOReturnSuccess {
            darkWakeAssertionID = assertionID
        } else {
            lastError = "Could not create the Dark Wake assertion (IOKit \(result))."
        }
    }

    private func endDarkWakeAssertion() {
        guard darkWakeAssertionID != Self.noAssertion else { return }
        IOPMAssertionRelease(darkWakeAssertionID)
        darkWakeAssertionID = Self.noAssertion
    }

    private func reconcileLocalTier(enabled: Bool) {
        desiredFullWake = enabled && localTurnCount > 0
        if desiredFullWake, idleSleepActivity == nil {
            idleSleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled],
                reason: "A local Nucleic agent is running")
        } else if !desiredFullWake, let activity = idleSleepActivity {
            ProcessInfo.processInfo.endActivity(activity)
            idleSleepActivity = nil
            endFullWakeActivity()
        }
        reconcileHelperLease()
    }

    private func reconcileHelperLease() {
        guard helperReconcileTask == nil else { return }
        helperReconcileTask = Task { [weak self] in
            guard let self else { return }
            while self.appliedFullWake != self.desiredFullWake {
                let target = self.desiredFullWake
                self.helperState = PowerHelperClient.shared.registerIfNeeded()
                do {
                    try await PowerHelperClient.shared.setFullWakeActive(target)
                    self.appliedFullWake = target
                    self.lastError = nil
                    if target { self.declareRemoteUserActivity() }
                    self.helperState = PowerHelperClient.shared.state
                } catch {
                    self.helperState = PowerHelperClient.shared.state
                    self.lastError = error.localizedDescription
                    if !target {
                        // A dead XPC connection releases its server-side lease automatically.
                        self.appliedFullWake = false
                        self.endFullWakeActivity()
                        break
                    }
                    try? await Task.sleep(for: .seconds(5))
                }
            }
            self.helperReconcileTask = nil
            if self.appliedFullWake != self.desiredFullWake {
                self.reconcileHelperLease()
            }
        }
    }

    private func helperConnectionLost() {
        guard appliedFullWake else { return }
        appliedFullWake = false
        endFullWakeActivity()
        reconcileHelperLease()
    }

    /// Promote an already-running Dark Wake after the privileged lid-sleep override is active.
    /// Remote activity keeps the components needed by an agent usable without pretending that a
    /// person touched the local keyboard (which would unnecessarily light an open display).
    private func declareRemoteUserActivity() {
        var assertionID = fullWakeActivityAssertionID
        let result = IOPMAssertionDeclareUserActivity(
            "A local Nucleic agent started during Dark Wake" as CFString,
            kIOPMUserActiveRemote,
            &assertionID)
        if result == kIOReturnSuccess {
            fullWakeActivityAssertionID = assertionID
        } else {
            lastError = "Could not promote Dark Wake for the local agent (IOKit \(result))."
        }
    }

    private func endFullWakeActivity() {
        guard fullWakeActivityAssertionID != Self.noAssertion else { return }
        IOPMAssertionRelease(fullWakeActivityAssertionID)
        fullWakeActivityAssertionID = Self.noAssertion
    }
}

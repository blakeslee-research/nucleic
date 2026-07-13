import Foundation
import IOKit.pwr_mgt
import NucleicCore

/// Keeps the Mac awake while "Block Sleep" is on in Settings ▸ General. Holds an IOKit
/// `PreventSystemSleep` assertion — the stronger assertion that keeps a closed-lid Mac in Dark Wake
/// instead of allowing full system sleep — so long-running chats, builds, or agent work can
/// continue. The display remains free to sleep.
///
/// A singleton so the one assertion is shared app-wide. The Settings toggle calls `setEnabled(_:)`
/// on change, and `applyStoredSetting()` re-applies the persisted choice at launch. Off by default
/// (opt-in): blocking sleep drains the battery, so nothing happens until the user asks for it.
@MainActor
final class SleepBlocker {
    static let shared = SleepBlocker()
    private init() {}

    private static let preventSystemSleep = "PreventSystemSleep" as CFString
    private static let noAssertion = IOPMAssertionID(0)

    /// `@AppStorage` key for the Settings switch. Off by default, so a plain `bool(forKey:)` (which
    /// reads an unset key as `false`) is exactly right here — no need for the `object(forKey:) as?
    /// Bool ?? true` opt-out dance used by on-by-default switches like the Dock bounce.
    static let enabledKey = "nucleic.power.blockSleep"
    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: enabledKey)
    }

    /// The in-flight IOKit power assertion while sleep is blocked. IOKit assertion ID zero is the
    /// sentinel for "no assertion", so it also makes repeated enable/disable calls idempotent.
    private var assertionID = noAssertion

    /// Begin the assertion if `enabled` and one isn't already held; end it if not. Idempotent — safe
    /// to call after every toggle and at launch.
    func setEnabled(_ enabled: Bool) {
        if enabled, assertionID == Self.noAssertion {
            var newAssertionID = Self.noAssertion
            let result = IOPMAssertionCreateWithName(
                Self.preventSystemSleep,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Block Sleep is on in Nucleic Settings" as CFString,
                &newAssertionID)
            if result == kIOReturnSuccess {
                assertionID = newAssertionID
            }
        } else if !enabled, assertionID != Self.noAssertion {
            IOPMAssertionRelease(assertionID)
            assertionID = Self.noAssertion
        }
    }

    /// Re-read the persisted switch and apply it. Called once at launch so a Mac that quit with the
    /// setting on comes back holding the assertion.
    func applyStoredSetting() {
        setEnabled(Self.isEnabled)
    }
}

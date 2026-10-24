import Foundation

// The host-side computer-use surface's protocol, key map and input types are the SDK's
// (HydrangeaWorkspaces/VM/Engine/MacVMSurface.swift, C1 D4+M3 move); the app keeps its notification.

extension Notification.Name {
    /// Posted (on the main thread) when the user closes an on-screen surface window — the base-build
    /// diagnostic monitor or the operator-assist viewer — directly (its close button) rather than via a
    /// Hide control. The `object` is the surface `name` (a `String`), so a listener can match a specific
    /// surface (e.g. the Settings "Show/Hide VM screen" toggle flips back to "Show" only for the
    /// base-provision surface). The surface itself re-parks the window off-screen regardless.
    public static let macVMObserverWindowClosed = Notification.Name("nucleic.macvm.observerWindowClosed")
}

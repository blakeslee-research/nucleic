import AppKit
import NucleicCore

/// The launch gate for user-relocated storage roots.
///
/// Runs `StorageLocationPreflight` before anything opens a store, and — when a relocated root
/// isn't reachable — holds the launch with a modal dialog until the user either reconnects the
/// drive or tells Nucleic to fall back to the default location. Deliberately blocking: the
/// alternative is launching on the defaults, which quietly creates a second, empty store beside
/// the user's real data and starts writing a divergent history into it.
///
/// `runModal()` is correct here and only here. There is no window to sheet onto (this is
/// `NucleicApp.init`, before any scene exists), and parking the main thread is the entire point —
/// nothing else may proceed until the answer is in.
enum StorageLaunchGate {
    /// Resolve the storage locations, blocking on a dialog for as long as any of them is
    /// unreachable. Returns only once every root is usable; quits the process if the user asks it
    /// to rather than accepting either escape.
    @MainActor
    static func resolveLocations(support: URL) -> ResolvedStorageLocations {
        let store = StorageLocationStore(
            fileURL: support.appendingPathComponent(StorageLocationStore.fileName))
        while true {
            let outcome = StorageLocationPreflight.run(store: store, dataRoot: support)
            guard outcome.isBlocking else { return outcome.locations }
            if let readError = outcome.readError {
                presentUnreadableSettings(readError, store: store)
            } else {
                presentUnavailableRoots(outcome.unavailable, store: store)
            }
            // Loop: re-run the preflight so a reconnected drive (or a reverted domain) is
            // re-checked against the disk rather than against what the dialog assumed.
        }
    }

    // MARK: - Missing roots

    @MainActor
    private static func presentUnavailableRoots(
        _ roots: [StorageLocationPreflight.UnavailableRoot], store: StorageLocationStore
    ) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText =
            roots.count == 1
            ? "\(roots[0].domain.displayName) isn’t available"
            : "Some Nucleic storage locations aren’t available"
        alert.informativeText =
            roots.map(\.explanation).joined(separator: "\n\n")
            + "\n\nNucleic won’t start until it can reach its storage — opening the default "
            + "location instead would create a second, empty copy and leave your real data behind."
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: roots.count == 1 ? "Use Default Location" : "Use Default Locations")
        alert.addButton(withTitle: "Quit Nucleic")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return  // Re-check; the user says the drive is back.
        case .alertSecondButtonReturn:
            confirmRevert(roots, store: store)
        default:
            exit(0)
        }
    }

    @MainActor
    private static func confirmRevert(
        _ roots: [StorageLocationPreflight.UnavailableRoot], store: StorageLocationStore
    ) {
        let confirm = NSAlert()
        confirm.messageText = "Use the default location?"
        confirm.informativeText =
            "Nucleic will go back to storing "
            + listing(roots.map { $0.domain.displayName.lowercased() })
            + " inside its Application Support folder. Nothing on the disconnected drive is "
            + "deleted — you can move it back later from Settings once the drive is available."
        confirm.addButton(withTitle: "Use Default")
        confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        for root in roots {
            do {
                try StorageLocationPreflight.revertToDefault(domain: root.domain, store: store)
            } catch {
                let failure = NSAlert()
                failure.alertStyle = .critical
                failure.messageText = "Couldn’t update the storage settings"
                failure.informativeText = error.localizedDescription
                failure.addButton(withTitle: "OK")
                failure.runModal()
                return
            }
        }
    }

    // MARK: - Unreadable settings file

    @MainActor
    private static func presentUnreadableSettings(
        _ detail: String, store: StorageLocationStore
    ) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "Nucleic can’t read its storage settings"
        alert.informativeText =
            "The file that records where Nucleic keeps your data couldn’t be read, so it doesn’t "
            + "know whether anything lives outside its usual folder.\n\n\(detail)\n\n"
            + "The file is at “\(store.fileURL.path)”. Resetting it makes Nucleic use its default "
            + "locations; anything you previously moved to another drive stays where it is, but "
            + "Nucleic will stop looking for it."
        alert.addButton(withTitle: "Try Again")
        alert.addButton(withTitle: "Quit Nucleic")
        alert.addButton(withTitle: "Reset to Default Locations")
        // "Quit" is second, so the default keystroke on a dialog nobody expected doesn't reset
        // anything; the destructive choice is deliberately the far button.

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return
        case .alertThirdButtonReturn:
            do {
                try store.save(StorageLocationsDocument())
            } catch {
                let failure = NSAlert()
                failure.alertStyle = .critical
                failure.messageText = "Couldn’t reset the storage settings"
                failure.informativeText = error.localizedDescription
                failure.addButton(withTitle: "OK")
                failure.runModal()
            }
        default:
            exit(0)
        }
    }

    // MARK: - Helpers

    private static func listing(_ items: [String]) -> String {
        switch items.count {
        case 0: ""
        case 1: items[0]
        case 2: "\(items[0]) and \(items[1])"
        default: items.dropLast().joined(separator: ", ") + ", and " + (items.last ?? "")
        }
    }
}

/// Quit and start a fresh instance.
///
/// A storage move changes paths that are resolved once at launch and then held by every live
/// engine, so the only honest way to adopt the new location is a clean process.
@MainActor
enum AppRelaunch {
    static func relaunch() {
        let target = Bundle.main.bundleURL
        let launcher = Process()
        launcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        if target.pathExtension == "app" {
            // `$0` rather than interpolation so a bundle path with spaces or quotes in it can't
            // reshape the command. `-n` starts a new instance even while this one is still exiting.
            launcher.arguments = ["-c", "sleep 1; exec /usr/bin/open -n \"$0\"", target.path]
        } else if let executable = Bundle.main.executableURL {
            // `swift run NucleicApp`: no bundle to open, so re-exec the binary directly.
            launcher.arguments = ["-c", "sleep 1; exec \"$0\"", executable.path]
        } else {
            NSApp.terminate(nil)
            return
        }
        try? launcher.run()
        NSApp.terminate(nil)
    }
}

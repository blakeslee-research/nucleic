import AppKit

/// The copy-paste fallback for Claude sign-in: shown only when Nucleic can't bind a loopback port
/// to catch the OAuth redirect automatically. The consent page renders an authorization code
/// (`code#state`); this asks the user to paste it back. Normal sign-ins never reach this — the
/// loopback path completes without any pasting.
enum ClaudeLoginPrompt {
    /// Present a modal asking for the pasted authorization code. Returns the trimmed code, or nil if
    /// the user cancelled. Always runs on the main actor (AppKit requirement).
    @MainActor
    static func requestCode(consentURL: URL) async -> String? {
        let alert = NSAlert()
        alert.messageText = "Finish signing in to Claude"
        alert.informativeText =
            "Your browser opened Anthropic's sign-in page. After you approve, it shows an "
            + "authorization code — paste it here to finish."
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "Paste the authorization code"
        alert.accessoryView = field
        alert.window.initialFirstResponder = field

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }
        let code = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return code.isEmpty ? nil : code
    }
}

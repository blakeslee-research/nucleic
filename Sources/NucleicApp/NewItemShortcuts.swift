import AppKit
import NucleicCore

/// The File ▸ New command chords (⌘N / ⌘⇧N / ⌘⌥N / ⌘T), matched from a raw key event.
///
/// These shortcuts are dispatched by `NewItemShortcutMonitor` below rather than left to the
/// menu-bar key equivalents alone. The menu path proved losable: with the home composer's
/// AppKit `NSTextView` holding first responder, SwiftUI's hosting-view key-equivalent bridge
/// would occasionally claim ⌘N without delivering it anywhere — the shortcut went dead until
/// the next hierarchy change (sending the draft, navigating) re-armed the bridge. A prior fix
/// (61cc25f68) hardened the presentation side with identity-based requests, but the loss here
/// is upstream of the store: the command action never ran at all. An `NSEvent` local monitor
/// sees every key-down before AppKit begins key-equivalent routing, so nothing in the
/// responder chain or SwiftUI's bridge can swallow the chord.
enum NewItemShortcut: Equatable {
    /// ⌘N — float the quick-launch composer; the chat starts in the background.
    case newChatBackground
    /// ⌘⇧N — float the composer; starting the chat jumps to the new session.
    case newChatForeground
    /// ⌘⌥N — float the composer straight into ephemeral (Scratch) chat mode.
    case newScratchChat
    /// ⌘T — the quick-add to-do sheet.
    case newTodo

    /// Match a key event's character + modifiers to a command, or nil for any other key.
    /// `key` is the event's `charactersIgnoringModifiers` (case-insensitive: ⌘⇧N reports "N").
    /// Only the chord-forming modifiers are compared, so Caps Lock, Fn, or numeric-pad state
    /// can't defeat a match — while a ⌃ or any extra modifier still correctly misses.
    static func match(key: String?, modifiers: NSEvent.ModifierFlags) -> NewItemShortcut? {
        let chord = modifiers.intersection([.command, .shift, .option, .control])
        switch (key?.lowercased(), chord) {
        case ("n", [.command]): return .newChatBackground
        case ("n", [.command, .shift]): return .newChatForeground
        case ("n", [.command, .option]): return .newScratchChat
        case ("t", [.command]): return .newTodo
        default: return nil
        }
    }
}

/// App-lifetime key-down monitor that owns the File ▸ New shortcuts (see `NewItemShortcut`
/// for why the menu bar can't be trusted with them). The menu items keep their key
/// equivalents for discoverability — and as a fallback path — but a matched event is
/// consumed here first, so the two paths can never double-fire.
@MainActor
enum NewItemShortcutMonitor {
    private static var monitor: Any?

    /// Install the monitor once, at launch. The monitor (and the store it drives) live for
    /// the life of the process, so it is never removed.
    static func install(store: AppStore) {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            // Local key-down monitors are always delivered on the main thread. (The isolated
            // closure reports back a Bool rather than the event: `assumeIsolated`'s result
            // must be Sendable, which `NSEvent` is not.)
            let consumed = MainActor.assumeIsolated { consume(event, store: store) }
            return consumed ? nil : event
        }
    }

    /// Act on a matched chord and return true to consume the event; false passes it through.
    private static func consume(_ event: NSEvent, store: AppStore) -> Bool {
        // An app-modal session (open/save panel, modal alert) disables the menu bar's New
        // commands; keep the shortcuts off there too. Sheets are window-modal — they don't
        // set `modalWindow` — so the shortcuts keep working over them, as they did via the menu.
        guard NSApp.modalWindow == nil else { return false }
        guard let shortcut = NewItemShortcut.match(
            key: event.charactersIgnoringModifiers,
            modifiers: event.modifierFlags)
        else { return false }
        // Menu key equivalents don't auto-repeat, so a held chord acts once. Still consumed:
        // the repeats belong to this chord, not to the field under focus.
        if !event.isARepeat {
            switch shortcut {
            case .newChatBackground: store.presentNewChatComposer(background: true)
            case .newChatForeground: store.presentNewChatComposer(background: false)
            case .newScratchChat: store.presentNewChatComposer(background: true, ephemeral: true)
            case .newTodo: store.presentQuickTodo()
            }
        }
        return true
    }
}

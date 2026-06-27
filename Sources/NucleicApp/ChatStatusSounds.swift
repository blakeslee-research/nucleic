import AppKit
import NucleicCore

/// Plays a macOS system sound when a chat finishes its work or starts needing the
/// user. Installed on `AppStore.chatStatusSoundHook` at launch (see `NucleicApp.init`),
/// so it fires only on live transitions — never on launch/resume. Each cue has its own
/// on/off switch in Settings ▸ Chats, both on by default.
enum ChatStatusSounds {
    /// `@AppStorage` keys for the two cues. Defaults are *on*, so we read with the
    /// `object(forKey:) as? Bool ?? true` dance: until the Settings view first binds
    /// (and writes a value), the key is unset, and a plain `bool(forKey:)` would read
    /// `false` — silencing the cue before the user has ever opened Settings.
    static let playOnDoneKey = "nucleic.chat.sound.done"
    static let playOnBlockedKey = "nucleic.chat.sound.blocked"

    static var playOnDone: Bool {
        UserDefaults.standard.object(forKey: playOnDoneKey) as? Bool ?? true
    }
    static var playOnBlocked: Bool {
        UserDefaults.standard.object(forKey: playOnBlockedKey) as? Bool ?? true
    }

    /// macOS system sounds (in /System/Library/Sounds), resolved by name. "Funk" marks
    /// a finished chat; "Pop" marks one that now needs the user.
    private static let doneSoundName = "Funk"
    private static let blockedSoundName = "Pop"

    /// Sound the cue for a settled chat transition, if its switch is on. Plays a fresh
    /// copy each time so back-to-back cues (e.g. two chats finishing at once) overlap
    /// rather than the second silently no-op'ing on an already-playing shared instance.
    @MainActor
    static func play(_ sound: ChatStatusSound) {
        let (enabled, name): (Bool, String)
        switch sound {
        case .done: (enabled, name) = (playOnDone, doneSoundName)
        case .blocked: (enabled, name) = (playOnBlocked, blockedSoundName)
        }
        guard enabled, let base = NSSound(named: NSSound.Name(name)) else { return }
        (base.copy() as? NSSound)?.play()
    }
}

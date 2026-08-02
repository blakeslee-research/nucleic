import AppKit
import Testing

@testable import NucleicApp

@Suite("File ▸ New shortcut matching")
struct NewItemShortcutTests {
    @Test func matchesEachChord() {
        #expect(NewItemShortcut.match(key: "n", modifiers: .command) == .newChatBackground)
        #expect(NewItemShortcut.match(key: "n", modifiers: [.command, .shift]) == .newChatForeground)
        #expect(NewItemShortcut.match(key: "n", modifiers: [.command, .option]) == .newScratchChat)
        #expect(NewItemShortcut.match(key: "t", modifiers: .command) == .newTodo)
    }

    /// ⌘⇧N delivers `charactersIgnoringModifiers` as an uppercase "N" (Shift applies to it);
    /// the match is case-insensitive so the shifted chord still lands.
    @Test func matchesShiftedUppercaseCharacter() {
        #expect(NewItemShortcut.match(key: "N", modifiers: [.command, .shift]) == .newChatForeground)
    }

    /// Caps Lock, Fn, and numeric-pad state ride along on real events; none of them may
    /// defeat a chord match.
    @Test func ignoresNonChordModifierNoise() {
        #expect(NewItemShortcut.match(
            key: "n", modifiers: [.command, .capsLock, .function]) == .newChatBackground)
        #expect(NewItemShortcut.match(
            key: "t", modifiers: [.command, .capsLock]) == .newTodo)
    }

    @Test func rejectsWrongOrExtraChordModifiers() {
        // Bare key, wrong modifier, or an extra chord-forming modifier all miss.
        #expect(NewItemShortcut.match(key: "n", modifiers: []) == nil)
        #expect(NewItemShortcut.match(key: "n", modifiers: .option) == nil)
        #expect(NewItemShortcut.match(key: "n", modifiers: [.command, .control]) == nil)
        #expect(NewItemShortcut.match(key: "n", modifiers: [.command, .shift, .option]) == nil)
        #expect(NewItemShortcut.match(key: "t", modifiers: [.command, .shift]) == nil)
        #expect(NewItemShortcut.match(key: "t", modifiers: [.command, .option]) == nil)
    }

    @Test func rejectsOtherKeys() {
        #expect(NewItemShortcut.match(key: "m", modifiers: .command) == nil)
        #expect(NewItemShortcut.match(key: "", modifiers: .command) == nil)
        #expect(NewItemShortcut.match(key: nil, modifiers: .command) == nil)
    }
}

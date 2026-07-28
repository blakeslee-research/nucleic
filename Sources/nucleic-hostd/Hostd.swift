import Foundation
import NucleicCore

// The Windows headless host (docs/WINDOWS_PORT.md §11): owns the AppStore graph, SyncHost,
// git, storage, and the wslc broker; the WinUI 3 renderer connects over loopback as a sync
// client. This target is declared (and compiled) only when the manifest evaluates on Windows.
//
// Placeholder entry point: the real bring-up — the `NucleicHeadless` factor-out shared with
// `Sources/nucleicd/Nucleicd.swift`, the single-instance mutex, the rendezvous file, and
// `SetConsoleCtrlHandler` — lands with work item 8 (docs/WINDOWS_PORT.md §12).
@main
struct Hostd {
    static func main() {
        FileHandle.standardError.write(
            Data("nucleic-hostd: not yet implemented (docs/WINDOWS_PORT.md §11)\n".utf8))
        exit(64)  // EX_USAGE: nothing to host yet
    }
}

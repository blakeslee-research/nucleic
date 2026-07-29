#if os(Windows)
import Foundation
import WinSDK

/// The registry half of the Windows environment (docs/WINDOWS_PORT.md §4.3).
///
/// `LoginShellPATH` exists because a macOS GUI app inherits launchd's minimal `PATH`. Windows has
/// no such hole — Explorer hands a process the fully merged machine + user environment — but it
/// has a smaller one: `Path` is *stored* in the registry, and a process only ever sees the copy it
/// was born with. Install Git (or `gh`, or a Node toolchain) while `nucleic-hostd` is running and
/// its own `PATH` never learns about it, so every host spawn keeps reporting "not found" until the
/// host is restarted. Reading the two authoritative keys closes that gap without a shell probe.
///
/// [CI-pending] First compiled by the `core` job in `.github/workflows/windows.yml`.
enum WindowsEnvironment {
    /// The persisted `Path`, machine entries first then user entries — the same order Windows
    /// itself composes them in when it builds a new process's environment. `nil` if neither key
    /// could be read, which sends `LoginShellPATH` to its inherited-PATH fallback.
    static func registryPATH() -> String? {
        let machine = registryValue(
            root: HKEY_LOCAL_MACHINE,
            subkey: #"SYSTEM\CurrentControlSet\Control\Session Manager\Environment"#,
            name: "Path")
        let user = registryValue(root: HKEY_CURRENT_USER, subkey: "Environment", name: "Path")
        let parts = [machine, user].compactMap { $0 }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: ";")
    }

    /// One string value, with `REG_EXPAND_SZ` references (`%SystemRoot%`, `%USERPROFILE%`)
    /// expanded — `RegGetValueW` does that by default, and an unexpanded `Path` entry would be a
    /// directory that exists nowhere.
    private static func registryValue(root: HKEY?, subkey: String, name: String) -> String? {
        var size: DWORD = 0
        let flags = DWORD(RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ)
        // Two-call idiom: probe for the byte length, then fetch.
        let probe = subkey.withCString(encodedAs: UTF16.self) { subkeyW in
            name.withCString(encodedAs: UTF16.self) { nameW in
                RegGetValueW(root, subkeyW, nameW, flags, nil, nil, &size)
            }
        }
        // Literal 0, not `ERROR_SUCCESS` — see the note in FilePermissions.swift.
        guard probe == 0, size > 0 else { return nil }

        // `size` is in bytes; the value is UTF-16 and includes its NUL terminator.
        var buffer = [UInt16](repeating: 0, count: Int(size) / MemoryLayout<UInt16>.size + 1)
        let read = subkey.withCString(encodedAs: UTF16.self) { subkeyW in
            name.withCString(encodedAs: UTF16.self) { nameW in
                buffer.withUnsafeMutableBytes { raw in
                    RegGetValueW(root, subkeyW, nameW, flags, nil, raw.baseAddress, &size)
                }
            }
        }
        guard read == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }, as: UTF16.self)
    }
}

// MARK: - POSIX environment mutation

// `setenv`/`unsetenv` are POSIX and absent from `ucrt`; the shared code (the blank-API-key scrub
// in `NucleicHeadless`, the runner credential vault's env landings, both headless hosts' transport
// default) calls them by those names. Supplying them here is the same stand-in move as
// `WindowsSignals.swift` — the call sites stay platform-free.
//
// `SetEnvironmentVariableW` rather than the CRT's `_putenv_s` because the Win32 environment block
// is what corelibs-foundation's `ProcessInfo.environment` reads and what `CreateProcess` hands a
// child; the CRT's private copy is read by nothing Nucleic runs.

/// POSIX `setenv`. Returns 0 on success, -1 on failure.
@discardableResult
public func setenv(_ name: String, _ value: String, _ overwrite: Int32) -> Int32 {
    if overwrite == 0, ProcessInfo.processInfo.environment[name] != nil { return 0 }
    let ok = name.withCString(encodedAs: UTF16.self) { nameW in
        value.withCString(encodedAs: UTF16.self) { valueW in
            SetEnvironmentVariableW(nameW, valueW)
        }
    }
    return ok.boolValue ? 0 : -1
}

/// POSIX `unsetenv`. A nil value deletes the variable on Windows.
@discardableResult
public func unsetenv(_ name: String) -> Int32 {
    let ok = name.withCString(encodedAs: UTF16.self) { SetEnvironmentVariableW($0, nil) }
    return ok.boolValue ? 0 : -1
}
#endif

#if os(Windows)
import Foundation


public typealias pid_t = Int32

let SIGKILL: Int32 = 9
let SIGTERM: Int32 = 15
let SIGINT: Int32 = 2
#endif

#if os(Windows)
extension Bool {
    @inline(__always) var boolValue: Bool { self }
}

func windowsResolveExecutable(_ name: String, path: String?) -> String? {
    let fm = FileManager.default
    let extensions = ((ProcessInfo.processInfo.environment["PATHEXT"] ?? ".COM;.EXE;.BAT;.CMD")
        .split(separator: ";", omittingEmptySubsequences: true).map(String.init))
    let hasExtension = extensions.contains {
        name.lowercased().hasSuffix($0.lowercased())
    }
    let candidates = hasExtension ? [name] : extensions.map { name + $0 } + [name]

    for directory in (path ?? "").split(separator: ";", omittingEmptySubsequences: true) {
        let base = String(directory)
        for candidate in candidates {
            let full = (base as NSString).appendingPathComponent(candidate)
            var isDirectory: ObjCBool = false
            if fm.fileExists(atPath: full, isDirectory: &isDirectory), !isDirectory.boolValue {
                return full
            }
        }
    }
    return nil
}
#endif

#if os(Windows)
import Foundation
import WinSDK



@discardableResult
func kill(_ pid: pid_t, _ sig: Int32) -> Int32 {
    guard pid > 0 else { return -1 }
    switch sig {
    case SIGKILL:
        return terminateProcess(pid) ? 0 : -1
    case SIGTERM, SIGINT:
        let event = DWORD(sig == SIGINT ? CTRL_C_EVENT : CTRL_BREAK_EVENT)
        return GenerateConsoleCtrlEvent(event, DWORD(pid)).boolValue ? 0 : -1
    default:
        return -1
    }
}

private func terminateProcess(_ pid: pid_t) -> Bool {
    guard let handle = OpenProcess(DWORD(PROCESS_TERMINATE), false, DWORD(pid)) else { return false }
    defer { CloseHandle(handle) }
    return TerminateProcess(handle, 137).boolValue
}


final class WindowsJobObject: @unchecked Sendable {
    private let handle: HANDLE

    init?(attaching pid: pid_t) {
        guard pid > 0, let job = CreateJobObjectW(nil, nil) else { return nil }
        var limits = JOBOBJECT_EXTENDED_LIMIT_INFORMATION()
        limits.BasicLimitInformation.LimitFlags = DWORD(JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE)
        _ = withUnsafeMutablePointer(to: &limits) { pointer in
            SetInformationJobObject(
                job, JobObjectExtendedLimitInformation, pointer,
                DWORD(MemoryLayout<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>.size))
        }
        guard let process = OpenProcess(
            DWORD(PROCESS_SET_QUOTA | PROCESS_TERMINATE), false, DWORD(pid))
        else {
            CloseHandle(job)
            return nil
        }
        defer { CloseHandle(process) }
        guard AssignProcessToJobObject(job, process).boolValue else {
            CloseHandle(job)
            return nil
        }
        handle = job
    }

    func terminate() {
        _ = TerminateJobObject(handle, 137)
    }

    deinit { CloseHandle(handle) }
}


func windowsProcessTable() -> [(pid: pid_t, ppid: pid_t)] {
    let snapshot = CreateToolhelp32Snapshot(DWORD(TH32CS_SNAPPROCESS), 0)
    guard snapshot != INVALID_HANDLE_VALUE else { return [] }
    defer { CloseHandle(snapshot) }

    var entry = PROCESSENTRY32W()
    entry.dwSize = DWORD(MemoryLayout<PROCESSENTRY32W>.size)
    guard Process32FirstW(snapshot, &entry).boolValue else { return [] }
    var table: [(pid: pid_t, ppid: pid_t)] = []
    repeat {
        table.append((pid: pid_t(entry.th32ProcessID), ppid: pid_t(entry.th32ParentProcessID)))
    } while Process32NextW(snapshot, &entry).boolValue
    return table
}

func windowsProcessCPUNanos(_ pid: pid_t) -> UInt64 {
    guard pid > 0,
        let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid))
    else { return 0 }
    defer { CloseHandle(handle) }
    var creation = FILETIME(), exit = FILETIME(), kernel = FILETIME(), user = FILETIME()
    guard GetProcessTimes(handle, &creation, &exit, &kernel, &user).boolValue else { return 0 }
    return (ticks(kernel) &+ ticks(user)) &* 100
}

func windowsProcessIOBytes(_ pid: pid_t) -> UInt64 {
    guard pid > 0,
        let handle = OpenProcess(DWORD(PROCESS_QUERY_LIMITED_INFORMATION), false, DWORD(pid))
    else { return 0 }
    defer { CloseHandle(handle) }
    var counters = IO_COUNTERS()
    guard GetProcessIoCounters(handle, &counters).boolValue else { return 0 }
    return counters.ReadTransferCount &+ counters.WriteTransferCount
}

private func ticks(_ time: FILETIME) -> UInt64 {
    UInt64(time.dwHighDateTime) << 32 | UInt64(time.dwLowDateTime)
}
#endif

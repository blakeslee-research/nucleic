import Foundation

// Windows substitutes for the Apple-only surface NucleicCore leans on (docs/WINDOWS_PORT.md
// §4.3). This directory is compiled ONLY on Windows (excluded in Package.swift elsewhere).
//
// Most of the non-Darwin stand-ins already live in shared files behind `#if !canImport(...)`
// guards and compile here unchanged:
//   • the `os.Logger` shim — PortableLogging.swift
//   • `LinuxSecretStore` (interim, until the DPAPI `CredentialStore` of §4.2 lands),
//     the `MacVMManager` stub (the VM service is likewise absent on Windows), and the
//     `ContainerResourceSample`/`ContainerKillDiagnosis`/`ContainerEngine.ControlPlaneProbe`
//     value mirrors — LinuxSupport.swift
//
// Unlike Linux, Windows compiles the REAL `Container/ContainerManager.swift` against the
// `SandboxEngine` protocol (docs/WINDOWS_PORT.md §3.1); the wslc engine that satisfies it
// lands in `Container/Windows/` (work item 6). The platform shims of §4.3 — ProcessTree,
// FilePermissions, FileWatcher, PowerBlocker, WindowsDNSSD, the NIO transports — land with
// work items 7–9 alongside the code that first needs them.

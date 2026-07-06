// swift-tools-version: 6.2
import PackageDescription

// The native in-guest automation agent for Nucleic's macOS VMs (docs/MACOS_VM_NATIVE_AGENT.md).
//
// A SEPARATE package from the main Nucleic one on purpose: the main package's platform floor is
// macOS 26 (the host app needs the macOS-26 containerization framework), but this binary runs INSIDE
// the guest — and the recommended computer-use guest is macOS 15 (Sequoia), because of the Tahoe
// framebuffer bug (docs/MACOS_VM.md §12.6). SwiftPM has no per-target platform floors, so the agent
// gets its own package with a macOS 14 floor (`SCScreenshotManager` is macOS 14+).
//
// Built on the HOST (scripts/build-vm-agent.sh wraps it into a signed NucleicVMAgent.app) and baked
// into the golden base image by scripts/provision-macos-guest.sh; never shipped with the host app.
let package = Package(
    name: "NucleicVMAgent",
    platforms: [.macOS(.v14)],
    targets: [
        // C shim for the AF_VSOCK listener: `struct sockaddr_vm` (<sys/vsock.h>) isn't surfaced to
        // Swift by the Darwin overlay, so the socket/bind/listen dance lives in C.
        .target(name: "CVsock"),
        // Pure, framework-light logic (wire constants, NDJSON line splitting, key-chord parsing) —
        // unit-testable on any Mac without TCC grants or a GUI session.
        .target(name: "VMAgentCore"),
        // The agent itself: vsock accept loop + the op handlers (AXUIElement / ScreenCaptureKit /
        // CGEvent). Swift 5 language mode: the handlers are thread-confined by construction (one
        // blocking thread per connection), which strict concurrency can't see past the CF/AX types.
        .executableTarget(
            name: "NucleicVMAgent",
            dependencies: ["CVsock", "VMAgentCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "VMAgentCoreTests", dependencies: ["VMAgentCore"]),
    ]
)

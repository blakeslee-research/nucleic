import AppKit
import Darwin
import Foundation
import NucleicCore
import Virtualization

// Standalone de-risking spike for the macOS-VM rework (sibling of `container-spike`). NOT part of the
// app. Drives the REAL `MacVMEngine` end-to-end to prove the Virtualization-framework path on a signed
// build:
//   • default mode — clone the golden base → boot the guest → `ssh` a command in it and capture stdout
//     (the `mac_vm_exec` agent path) → teardown.
//   • `NUCLEIC_MACVM_BUILD_BASE=1` — run the one-time base install instead (download/point-to the macOS
//     restore image and install it into the base bundle). Long-running; then provision separately
//     (scripts/provision-macos-guest.sh) before the default mode can SSH in.
//
// Build + run (must be signed with the virtualization entitlement, exactly like the app):
//   swift build --product macvm-spike
//   codesign --force --sign - --entitlements signing/spike.entitlements .build/.../macvm-spike
//   # 1) build the base once (≈14 GB download + multi-minute install), then provision it:
//   NUCLEIC_MACVM_BUILD_BASE=1 NUCLEIC_MACVM_IPSW=/path/to/UniversalMac.ipsw .build/.../macvm-spike
//   # 2) with a provisioned base present, prove the clone/boot/exec/teardown path:
//   .build/.../macvm-spike

func log(_ s: String) { FileHandle.standardError.write(Data((s + "\n").utf8)) }
func die(_ s: String) -> Never { log("✗ SPIKE FAIL: \(s)"); exit(1) }

func buildBase(_ engine: MacVMEngine) async throws {
    log("[base] MacVMEngine.buildBaseImage — resolve restore image + install macOS …")
    let ipsw = ProcessInfo.processInfo.environment["NUCLEIC_MACVM_IPSW"]
    if let ipsw { log("      using local restore image: \(ipsw)") } else {
        log("      no NUCLEIC_MACVM_IPSW set — fetching the latest supported restore image (~14 GB)")
    }
    try await engine.buildBaseImage(localRestoreImagePath: ipsw)
    log("✓ base install complete. Now provision it (Setup Assistant + scripts/provision-macos-guest.sh)")
    log("  before the default spike mode can SSH into a clone.")
}

func runRoundTrip(_ engine: MacVMEngine) async throws {
    let spec = MacVMSpec(name: "nucleic-macvm-spike", mounts: [], workdir: nil)

    log("[1/3] MacVMEngine.ensureRunning — clone base + boot + wait for SSH …")
    let (name, ip) = try await engine.ensureRunning(spec)
    log("      up: name=\(name) ip=\(ip)")

    log("[2/3] MacVMEngine.run — ssh a command in the guest and capture stdout …")
    let (code, out, err) = try await engine.run(
        name: name, command: "echo macvm-stdio-ok; sw_vers -productVersion", workdir: nil)
    log("      exit=\(code)")
    log("      stdout=\(out)")
    if !err.isEmpty { log("      stderr=\(err)") }

    // Computer-use path: capture the VM screen (needs a computer-use-provisioned base — auto-login +
    // Screen Recording TCC). Best-effort: reports the screenshot size, or why it came back empty.
    log("[2b/3] MacVMEngine.performComputerAction(screenshot) — capture the VM screen …")
    let (shot, shotSummary) = try await engine.performComputerAction(
        name: name, action: "screenshot", x: nil, y: nil, text: nil,
        scrollDirection: nil, scrollAmount: nil, durationMs: nil)
    if let shot {
        log("      screenshot ok: \(shot.count) base64 chars — \(shotSummary)")
    } else {
        log("      screenshot empty (expected unless the base is computer-use-provisioned): \(shotSummary)")
    }

    log("[3/3] MacVMEngine.remove (teardown) …")
    _ = await engine.remove(name: name)

    let ok = code == 0 && out.contains("macvm-stdio-ok")
    log("")
    log("─── RESULTS ───")
    log("  clone + boot + ssh exec + stdout (full MacVMEngine path) : \(ok ? "PASS ✓" : "FAIL ✗")")
    if ok {
        log("✓ SPIKE PASS — the app's macOS-VM clone-and-run path works end-to-end on this machine.")
        exit(0)
    }
    die("macOS-VM path check failed (see above)")
}

func run() async throws {
    guard MacVMEngine.isSupported else {
        die(MacVMEngine.unsupportedReason ?? "MacVMEngine.isSupported == false")
    }
    // Uses the app's default storage root, so a base built/provisioned by an earlier run (or the
    // Settings action) is found and reused.
    let engine = MacVMEngine()
    if ProcessInfo.processInfo.environment["NUCLEIC_MACVM_BUILD_BASE"] == "1" {
        try await buildBase(engine)
        exit(0)
    }
    try await runRoundTrip(engine)
}

// Virtualization.framework delivers VM callbacks on dispatch queues; keep the process alive with a
// run loop while the async work drives the VM (run() calls exit()).
setbuf(stderr, nil)
log("macvm-spike: starting")
Task {
    do { try await run() } catch { die("threw: \(error)") }
}
dispatchMain()

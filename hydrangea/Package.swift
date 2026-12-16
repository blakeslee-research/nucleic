// swift-tools-version: 6.2
import Foundation
import PackageDescription

// TailscaleKit has no SwiftPM distribution. Declare its binary target only when
// the locally built artifact exists; HydrangeaTailnet builds without it. In the monorepo,
// scripts/build-tailscalekit.sh (`make tailscalekit`) stages it here.
let tailscaleKitAvailable = FileManager.default.fileExists(
    atPath: Context.packageDirectory + "/third_party/TailscaleKit/TailscaleKit.xcframework")

// The embedding app's build channel (the monorepo's NUCLEIC_CHANNEL). HydrangeaMesh keys its
// per-channel LAN port and tailnet node name on it so coexisting channels do not contend.
// Absent (standalone SDK builds, child CI) means the dev channel. Keep this mapping identical
// to the monorepo root manifest's.
let channelDefine: String = {
    switch (Context.environment["NUCLEIC_CHANNEL"] ?? "dev").lowercased() {
    case "stable", "prod", "release": return "NUCLEIC_STABLE"
    case "rc", "candidate": return "NUCLEIC_RC"
    case "beta": return "NUCLEIC_BETA"
    case "canary": return "NUCLEIC_CANARY"
    default: return "NUCLEIC_DEV"
    }
}()

// Windows protocol-only CI leg (the monorepo's docs/WINDOWS_PORT.md §13): `HYDRANGEA_PROTOCOL_ONLY=1`
// narrows the Windows manifest to HydrangeaProtocol and its tests, because `swift test` builds every
// declared target. Manifest-evaluation-time env, like NUCLEIC_CHANNEL; ignored on other platforms.
// HydrangeaProtocol does not depend on HydrangeaHostSafety, so that leaf stays out of this leg too.
#if os(Windows)
let protocolOnly = Context.environment["HYDRANGEA_PROTOCOL_ONLY"] == "1"
#else
let protocolOnly = false
#endif

let protocolTarget: Target = .target(
    name: "HydrangeaProtocol",
    dependencies: [
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        // SwiftPM/swiftbuild narrows a package product dependency to the platforms of the *narrowest*
        // declaration anywhere in the package, so a condition here is package-wide. NIOCore,
        // NIOPosix and NIOHTTP1 also back `HydrangeaPluginKit`'s control-socket listener, which the
        // macOS app links; with only [.linux, .windows] here the kit loses all three on macOS
        // ("unable to resolve module dependency 'NIOCore'"). Keep `.macOS` on these three, and do
        // not narrow them again. NIOFoundationCompat gets `.macOS` too: with NIOCore resolvable on
        // macOS, `NIOClientFrameChannel` (gated by `canImport(NIOCore/NIOFoundationCompat/NIOPosix)`,
        // which SwiftPM's shared module directory can satisfy without a link dependency) compiles
        // and calls `ByteBuffer.readData`, so an executable that links HydrangeaProtocol without
        // NucleicCore (nucleic-smoke, nucleic-punch-harness) needs the library on its link line.
        // iOS stays out: none of these conditions name it.
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOHTTP1", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOWebSocket", package: "swift-nio",
            condition: .when(platforms: [.linux, .windows])),
        .product(
            name: "NIOFoundationCompat", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOSSL", package: "swift-nio-ssl",
            condition: .when(platforms: [.linux, .windows])),
    ],
    linkerSettings: [
        .linkedLibrary("ws2_32", .when(platforms: [.windows])),
        .linkedLibrary("iphlpapi", .when(platforms: [.windows])),
    ])

let tailnetTarget: Target = .target(
    name: "HydrangeaTailnet",
    dependencies: ["HydrangeaProtocol"] + (tailscaleKitAvailable ? ["TailscaleKit"] : []))

let hydrangeaTransferTarget: Target = .target(
    name: "HydrangeaTransfer",
    dependencies: [
        "HydrangeaProtocol",
        "HydrangeaCore",
        "HydrangeaHostSafety",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ])

let hydrangeaMeshTarget: Target = .target(
    name: "HydrangeaMesh",
    dependencies: [
        "HydrangeaProtocol", "HydrangeaTailnet", "HydrangeaTransfer", "HydrangeaCore",
        // `CastTip` and `WireSessionSummary` are Continuity's; SyncHostBridge names both.
        "HydrangeaContinuity",
        // The LAN listener and dialer on platforms without Network.framework (NIOLANTransport).
        // Same platform set as HydrangeaProtocol's declaration, so nothing narrows package-wide.
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
    ],
    // LANListener.channelPreferredPort and the tailnet node name read the channel define.
    swiftSettings: [.define(channelDefine)])

// The host-safety leaf (decision H3-D274, hydrangea/docs/HYDRANGEA_HOST_GIT_HARDENING_PLAN.md):
// the spawn and host-git safety code the package's runners and the embedding app share. It depends
// on nothing of Hydrangea, and HydrangeaProtocol does not depend on it (the iPhone client never
// builds it). Not SDK surface: its default access is `package`, and the only declarations visible
// outside this package are `@_spi(HostSafety) public` ones on the owner's approved list,
// Sources/HydrangeaHostSafety/SPI-APPROVED.txt, held there by `tools/hydrangea-purity/check.py
// --surface`. The library product exists only so that the root package can name the module.
let hostSafetyTarget: Target = .target(
    name: "HydrangeaHostSafety",
    dependencies: [],
    exclude: ["SPI-APPROVED.txt", "README.md"])

let hostSafetyTestsTarget: Target = .testTarget(
    name: "HydrangeaHostSafetyTests",
    dependencies: ["HydrangeaHostSafety"])

let hydrangeaCoreTarget: Target = .target(
    name: "HydrangeaCore",
    dependencies: [
        "HydrangeaProtocol",
        // SpawnSignalMask (GitRunner's posix_spawn path, Linux).
        "HydrangeaHostSafety",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        // The operating system's SQLite on Linux (glibc and the static musl build); Darwin imports
        // the SDK's own `SQLite3`. A target dependency's condition is not package-wide.
        .target(name: "CHydrangeaSQLite", condition: .when(platforms: [.linux])),
    ])

// The system SQLite (OPT-1.2): one copy per process. The embedding app links the system libsqlite3
// through GRDB already; a private amalgamation here would collide with it. On the static musl
// build the sysroot's libsqlite3.a comes from scripts/build-nucleicd-linux.sh. A Linux build needs
// libsqlite3-dev. No `pkgConfig:` on purpose: it would put the HOST's library directory on the static
// musl cross link and pull in the host's libsqlite3 (found 2026-12-14; the module map's `link "sqlite3"`
// is enough). Windows would link `winsqlite3` (not built today).
let sqliteSystemLibraryTarget: Target = .systemLibrary(
    name: "CHydrangeaSQLite",
    providers: [.apt(["libsqlite3-dev"]), .brew(["sqlite"])])

let hydrangeaMirrorTarget: Target = .target(
    name: "HydrangeaMirror",
    dependencies: ["HydrangeaProtocol", "HydrangeaCore"])

let hydrangeaContinuityTarget: Target = .target(
    name: "HydrangeaContinuity",
    dependencies: ["HydrangeaProtocol"])

// Live project convergence (docs/HYDRANGEA_CONVERGENCE_B5_PLAN.md §2.1): the follower's git rules
// and, from wave 2, the lane capturer and applier. Its own target rather than Continuity because
// it needs HydrangeaCore (git, the chunker, sealing), which must not reach under the mesh.
let hydrangeaConvergenceTarget: Target = .target(
    name: "HydrangeaConvergence",
    dependencies: ["HydrangeaProtocol", "HydrangeaCore", "HydrangeaHostSafety"])

let hydrangeaNodeTarget: Target = .target(
    name: "HydrangeaNode",
    dependencies: [
        "HydrangeaProtocol",
        "HydrangeaTailnet",
        "HydrangeaMesh",
        "HydrangeaCore",
        "HydrangeaHostSafety",
        "HydrangeaContinuity",
        "HydrangeaTransfer",
        "HydrangeaMirror",
        "HydrangeaConvergence",
        "HydrangeaTrace",
        // C5 decision 9: the lease service uses the workspace model itself (Foundation-only).
        "HydrangeaWorkspaces",
        // Track V wave V2: the node routes vault-entry/ kinds to the vault replicator.
        "HydrangeaVault",
    ])

// The trace model's pure logic (hydrangea/docs/HYDRANGEA_TRACE_C3_PLAN.md §1.1): step matching,
// scopes, coalescing, summaries and the legacy-row converter. Foundation-only by choice, so it
// tests without a node and is reusable by a headless daemon and by drills.
let hydrangeaTraceTarget: Target = .target(
    name: "HydrangeaTrace",
    dependencies: ["HydrangeaProtocol"])

// The remote transcript projection and its flat render-diff ABI: pure Foundation +
// HydrangeaProtocol model folding, with no UI framework and no conditional compilation.
// Positioned here ahead of Phase 13. The root package's duplicate NucleicRemoteProjection
// target was removed (OPT-0.10): the root builds this target; the iOS app compiles the
// five pure-model sources directly, and the convergence gate maps those two copies.
let remoteProjectionTarget: Target = .target(
    name: "HydrangeaRemoteProjection",
    dependencies: ["HydrangeaProtocol"])

// The unified projection store: schema-blind folding of wire DTOs into lineage, project pools,
// connectivity and approval buckets. Foundation + HydrangeaProtocol only, so every platform the
// protocol reaches — including iOS — can link it.
let projectionStoreTarget: Target = .target(
    name: "HydrangeaProjectionStore",
    dependencies: ["HydrangeaProtocol"])

// The agent-runtime port (docs/HYDRANGEA_RUNTIME_PORT.md): the backend protocol, its run/resume
// specs and process vocabulary, and the host port a runtime host implements. Foundation +
// HydrangeaProtocol only — no NIO, no Apple frameworks, no conditional platform code — so the app,
// a headless daemon and a test can each host it.
let runtimeTarget: Target = .target(
    name: "HydrangeaRuntime",
    dependencies: ["HydrangeaProtocol", "HydrangeaWorkspaces", "HydrangeaHostSafety"])

// The portable workspace model (hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §1, platform plan C1):
// workspace classes, the host profile, specs, exec attribution, local leases, policy, the
// host-supplied naming/artifacts/guest contract, and the engine protocols. Foundation +
// HydrangeaProtocol only, so it builds and tests on every platform; HydrangeaRuntime re-exports it.
// The platform engines (HydrangeaWorkspacesDarwin/Linux/Windows) are separate targets added by their
// slices. tools/hydrangea-purity gates the brand stem in every HydrangeaWorkspace* directory.
let workspacesTarget: Target = .target(
    name: "HydrangeaWorkspaces",
    dependencies: ["HydrangeaProtocol"])

let workspacesTestsTarget: Target = .testTarget(
    name: "HydrangeaWorkspacesTests",
    dependencies: ["HydrangeaWorkspaces", "HydrangeaProtocol"])

// The workspace-exec port's adapter (C1 plan §5.1, slice D5): HydrangeaRuntime's
// HydrangeaWorkspaceExecPort over a host's exec providers (local leases, exec with typed session
// attribution, the post-mortem) and its endpoint binder. Foundation-only like the two modules it
// joins; the embedding app and hydrangead both build it.
let workspaceRuntimeTarget: Target = .target(
    name: "HydrangeaWorkspaceRuntime",
    dependencies: ["HydrangeaRuntime", "HydrangeaWorkspaces", "HydrangeaProtocol"])

let workspaceRuntimeTestsTarget: Target = .testTarget(
    name: "HydrangeaWorkspaceRuntimeTests",
    dependencies: [
        "HydrangeaWorkspaceRuntime", "HydrangeaRuntime", "HydrangeaWorkspaces",
        "HydrangeaProtocol", "HydrangeaTestSupport",
    ])

// The host-side MDM plane for macOS guests (C1 plan §2.3, slice M1; docs/MACOS_VM_MDM.md in the
// monorepo): the local CA, the device identity and its hand-rolled PKCS#12, the enrollment profile,
// the command queue and the check-in protocol. Every product string arrives in a
// MacOSBaseImageBranding value. Pure Swift + crypto/ASN.1, so it builds and tests on Linux; the one
// Darwin-only surface (the NWListener + TLS server, MDMServer) is behind `#if canImport(Network)`.
// Its golden corpus is hydrangea/fixtures/macos-base/v1. `Crypto` is Linux/Windows-only like
// everywhere else in this package (a product condition is package-wide; Darwin uses CryptoKit).
let workspacesMDMTarget: Target = .target(
    name: "HydrangeaWorkspacesMDM",
    dependencies: [
        "HydrangeaWorkspaces",
        .product(name: "X509", package: "swift-certificates"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        .product(name: "_CryptoExtras", package: "swift-crypto"),
    ])

let workspacesMDMTestsTarget: Target = .testTarget(
    name: "HydrangeaWorkspacesMDMTests",
    dependencies: [
        "HydrangeaWorkspacesMDM",
        "HydrangeaWorkspaces",
        .product(name: "X509", package: "swift-certificates"),
        .product(name: "SwiftASN1", package: "swift-asn1"),
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        .product(name: "_CryptoExtras", package: "swift-crypto"),
    ])

// The Linux-host workspace engines (C1 plan §4). Slice L3 is the probe and the no-KVM ladder:
// /dev/kvm (cloud-hypervisor microVMs, L2), else a hydrangeaOS host kernel whose gate accepts this
// process as writer (host-kernel engine over crun, K2), else shell-only. Every source is
// `#if os(Linux)`, so the module is empty on Darwin and Windows. L2's microVM engine is the vendored
// Containerization's LinuxContainer over a cloud-hypervisor VirtualMachineManager, so the target
// depends on Containerization on Linux only (the Darwin app links it separately, macOS-conditioned).
// Its CArchive links the system libarchive, libbz2, liblzma, zlib and libcrypto: a Linux build needs
// libarchive-dev, libbz2-dev, liblzma-dev, zlib1g-dev and libssl-dev.
let workspacesLinuxTarget: Target = .target(
    name: "HydrangeaWorkspacesLinux",
    dependencies: [
        "HydrangeaWorkspaces", "HydrangeaProtocol", "HydrangeaHostSafety",
        // [.macOS, .linux], the same list as workspacesDarwinTarget: a product condition is
        // package-wide (see the note in protocolTarget), so the two must not differ.
        .product(
            name: "Containerization", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
        .product(
            name: "ContainerizationOCI", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
        .product(
            name: "ContainerizationExtras", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
    ])

let workspacesLinuxTestsTarget: Target = .testTarget(
    name: "HydrangeaWorkspacesLinuxTests",
    dependencies: ["HydrangeaWorkspacesLinux", "HydrangeaWorkspaces", "HydrangeaProtocol"])

// The macOS-host container engine (C1 plan §2.1, the W5 move): the Apple-containerization engine
// (`ContainerizationWorkspaceEngine`, over the vendored Containerization and Virtualization), its
// rootfs/clone/GC half, the guest process handle, the memory balloon, the single-blob OCI artifact
// fetch and the kernel gate transport, moved from the monorepo app with every product value
// host-supplied. Every source is `#if os(macOS)`, so the module is empty on Linux and Windows. The
// Containerization condition is [.macOS, .linux] because a product condition is package-wide and
// HydrangeaWorkspacesLinux needs it on Linux (the note in protocolTarget).
let workspacesDarwinTarget: Target = .target(
    name: "HydrangeaWorkspacesDarwin",
    dependencies: [
        "HydrangeaWorkspaces", "HydrangeaProtocol", "HydrangeaRuntime",
        // The Virtualization VM engine and its macOS base-image pipeline (the D4+M3 move): the
        // pipeline drives the local MDM plane, and the engine reads the core's portable shims.
        "HydrangeaWorkspacesMDM", "HydrangeaCore",
        .product(
            name: "Containerization", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
        .product(
            name: "ContainerizationOCI", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
        .product(
            name: "ContainerizationExtras", package: "containerization",
            condition: .when(platforms: [.macOS, .linux])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
    ],
    linkerSettings: [.linkedFramework("Virtualization", .when(platforms: [.macOS]))])

let workspacesDarwinTestsTarget: Target = .testTarget(
    name: "HydrangeaWorkspacesDarwinTests",
    dependencies: ["HydrangeaWorkspacesDarwin", "HydrangeaWorkspaces", "HydrangeaProtocol"])

// The code every agent plugin shares (docs/HYDRANGEA_PLUGINS_A2_PLAN.md, platform plan A2). Plugins and
// the kit live under `hydrangea/Plugins`, which the monorepo root also uses for a SwiftPM build-tool
// plugin, so these are ordinary `.target`s with an explicit `path:`; they must never be `.plugin`s.
// A plugin depends on this kit, `HydrangeaRuntime` and `HydrangeaProtocol`, and on nothing else (no
// mesh, no node, no Nucleic module); tools/hydrangea-purity scans the directory. Per-backend plugin
// targets are declared when their first source file lands (P9a–d): SwiftPM rejects an empty target.
let pluginKitTarget: Target = .target(
    name: "HydrangeaPluginKit",
    dependencies: [
        "HydrangeaRuntime", "HydrangeaProtocol",
        // The control-socket listener. Same platform set as HydrangeaProtocol's declaration (a
        // product condition is package-wide, see the note there); iOS never builds this kit.
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOHTTP1", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
    ],
    path: "Plugins/HydrangeaPluginKit")

// The Codex agent plugin (A2 P9a): the app-server and `codex exec` decoders, decision mapping, step
// boundary and gate-ownership overrides; the two backends follow once their host types leave. Its
// one dependency beyond the plugin trio is swift-crypto off Apple platforms, for the step boundary's
// rollout SHA-256 (CryptoKit on Apple), declared with the same condition as the SDK targets above.
let pluginCodexTarget: Target = .target(
    name: "HydrangeaPluginCodex",
    dependencies: [
        "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ],
    path: "Plugins/HydrangeaPluginCodex")

// The ACP agent plugin (A2 P9c): one generic Agent Client Protocol client for the five ACP ids — the
// `session/update` decoder, the permission-outcome mapping, the handshake and prompt rendering; the
// backend and the per-agent profiles follow once their host types leave.
let pluginACPTarget: Target = .target(
    name: "HydrangeaPluginACP",
    dependencies: ["HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol"],
    path: "Plugins/HydrangeaPluginACP")

// The Grok Build agent plugin (A2 P9b): the `grok -p` stream decoder, command line, and the per-turn
// hook and project MCP config writers. Its stream decoder reuses the ACP plugin's tool-call decoding,
// the one plugin-to-plugin edge (both are plugins, so the purity rule still holds). swift-crypto off
// Apple platforms is for the sign-in flow's PKCE SHA-256 (A2 P10; CryptoKit on Apple).
let pluginGrokTarget: Target = .target(
    name: "HydrangeaPluginGrok",
    dependencies: [
        "HydrangeaPluginACP", "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ],
    path: "Plugins/HydrangeaPluginGrok")

// The Claude Code agent plugin (A2 P9d): the `stream-json` decoder, the permission-reply mapping, the
// A4 step boundary (the `PreToolUse` http hook and its `defer` protocol, the A5 resume plan) and the
// command-line pieces; the backend follows once its host types leave. Like Codex, its one dependency
// beyond the plugin trio is swift-crypto off Apple platforms, for the step boundary's transcript
// SHA-256 (CryptoKit on Apple).
let pluginClaudeTarget: Target = .target(
    name: "HydrangeaPluginClaude",
    dependencies: [
        "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ],
    path: "Plugins/HydrangeaPluginClaude")

// Shared test fixtures — in-memory channels, listeners and dialers, a scriptable host bridge,
// polling — for the SDK's own test targets and the embedding monorepo's app tests. Test-only: no
// production target may depend on it.
let testSupportTarget: Target = .target(
    name: "HydrangeaTestSupport",
    dependencies: [
        "HydrangeaProtocol", "HydrangeaCore", "HydrangeaMesh", "HydrangeaContinuity",
        "HydrangeaRuntime",
    ])

// The platform sources behind HydrangeaHostConditionSource (docs/HYDRANGEA_EVACUATION_B1_PLAN.md
// §1.3): IOKit and ProcessInfo on macOS, sysfs and procfs on Linux, and an adapter for the
// Windows broker's pushes. It depends on HydrangeaProtocol only, and HydrangeaNode does not
// depend on it: the host builds the source and hands it to the node, which never polls the OS.
let hostSensingTarget: Target = .target(
    name: "HydrangeaHostSensing",
    dependencies: ["HydrangeaProtocol"],
    linkerSettings: [.linkedFramework("IOKit", .when(platforms: [.macOS]))])

let pluginKitTestsTarget: Target = .testTarget(
    name: "HydrangeaPluginKitTests",
    dependencies: [
        "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol", "HydrangeaTestSupport",
    ],
    path: "Tests/HydrangeaPluginKitTests")

let pluginCodexTestsTarget: Target = .testTarget(
    name: "HydrangeaPluginCodexTests",
    dependencies: [
        "HydrangeaPluginCodex", "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        "HydrangeaTestSupport",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ],
    path: "Tests/HydrangeaPluginCodexTests",
    // The captured wire transcripts the decoder tests replay, read through #filePath.
    exclude: ["Fixtures"])

let pluginACPTestsTarget: Target = .testTarget(
    name: "HydrangeaPluginACPTests",
    dependencies: [
        "HydrangeaPluginACP", "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        "HydrangeaTestSupport",
    ],
    path: "Tests/HydrangeaPluginACPTests",
    // The captured ACP transcripts the decoder tests replay, read through #filePath.
    exclude: ["Fixtures"])

let pluginGrokTestsTarget: Target = .testTarget(
    name: "HydrangeaPluginGrokTests",
    dependencies: [
        "HydrangeaPluginGrok", "HydrangeaPluginACP", "HydrangeaPluginKit", "HydrangeaRuntime",
        "HydrangeaProtocol", "HydrangeaTestSupport",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ],
    path: "Tests/HydrangeaPluginGrokTests")

let pluginClaudeTestsTarget: Target = .testTarget(
    name: "HydrangeaPluginClaudeTests",
    dependencies: [
        "HydrangeaPluginClaude", "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaProtocol",
        "HydrangeaTestSupport",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
        // The token proxy's live-transport tests run against a NIO loopback upstream (A2 P8).
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
        .product(
            name: "NIOPosix", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
    ],
    path: "Tests/HydrangeaPluginClaudeTests",
    // The recorded stream-json captures and the F4 step-boundary evidence the tests replay, read
    // through #filePath.
    exclude: ["Fixtures"])

let protocolTestsTarget: Target = .testTarget(
    name: "HydrangeaProtocolTests",
    dependencies: ["HydrangeaProtocol"])

let runtimeTestsTarget: Target = .testTarget(
    name: "HydrangeaRuntimeTests",
    dependencies: ["HydrangeaRuntime", "HydrangeaProtocol", "HydrangeaTestSupport"])

let hydrangeaTestsTarget: Target = .testTarget(
    name: "HydrangeaCoreTests",
    dependencies: ["HydrangeaCore", "HydrangeaHostSafety"])

let hydrangeaContinuityTestsTarget: Target = .testTarget(
    name: "HydrangeaContinuityTests",
    dependencies: ["HydrangeaContinuity", "HydrangeaProtocol", "HydrangeaTestSupport"])

let hydrangeaConvergenceTestsTarget: Target = .testTarget(
    name: "HydrangeaConvergenceTests",
    // HostSensing too: its tree-change sources are this target's watchers (B5 S1).
    dependencies: [
        "HydrangeaConvergence", "HydrangeaProtocol", "HydrangeaCore", "HydrangeaHostSensing",
    ])

let hydrangeaMeshTestsTarget: Target = .testTarget(
    name: "HydrangeaMeshTests",
    dependencies: [
        "HydrangeaMesh",
        "HydrangeaCore",
        "HydrangeaContinuity",
        "HydrangeaProtocol",
        "HydrangeaTailnet",
        "HydrangeaTestSupport",
    ])

let hydrangeaNodeTestsTarget: Target = .testTarget(
    name: "HydrangeaNodeTests",
    dependencies: [
        "HydrangeaNode", "HydrangeaProtocol", "HydrangeaCore", "HydrangeaTransfer",
        "HydrangeaMirror",
        "HydrangeaTrace",
        "HydrangeaWorkspaceRuntime", "HydrangeaRuntime", "HydrangeaToolServer", "HydrangeaPluginKit",
        "HydrangeaVault",
        // V3 P6's fill tests register P4's fake executor on a node (HydrangeaNodeVaultFillTests imports it).
        "HydrangeaVaultExecutorConformance",
        "HydrangeadCore", "HydrangeadControl",
    ],
    exclude: ["Fixtures", "Drills/Scenarios"])

let hydrangeaTraceTestsTarget: Target = .testTarget(
    name: "HydrangeaTraceTests",
    dependencies: ["HydrangeaTrace", "HydrangeaProtocol"])

let hostSensingTestsTarget: Target = .testTarget(
    name: "HydrangeaHostSensingTests",
    dependencies: ["HydrangeaHostSensing", "HydrangeaProtocol"])

let hydrangeaMirrorTestsTarget: Target = .testTarget(
    name: "HydrangeaMirrorTests",
    dependencies: ["HydrangeaMirror", "HydrangeaProtocol", "HydrangeaCore"])

let hydrangeaTransferTestsTarget: Target = .testTarget(
    name: "HydrangeaTransferTests",
    dependencies: ["HydrangeaTransfer", "HydrangeaProtocol", "HydrangeaCore"])

let remoteProjectionTestsTarget: Target = .testTarget(
    name: "HydrangeaRemoteProjectionTests",
    dependencies: ["HydrangeaRemoteProjection", "HydrangeaProtocol"])

let projectionStoreTestsTarget: Target = .testTarget(
    name: "HydrangeaProjectionStoreTests",
    dependencies: ["HydrangeaProjectionStore", "HydrangeaProtocol"])

// The SDK's generic MCP tool-endpoint server (platform plan D1, docs/HYDRANGEA_HYDRANGEAD_D1_PLAN.md):
// transport (loopback TCP and Unix sockets, token-multiplexed), session binding, bearer tokens, the
// host-filled tool registry and the approval round-trip; the permission prompt is its only built-in
// tool. It implements HydrangeaToolEndpointPort and the workspace endpoint binder, and reuses the
// plugin kit's NIO control-socket listener. Its lease golden is hydrangea/fixtures/tool-endpoint-lease/v1.
let toolServerTarget: Target = .target(
    name: "HydrangeaToolServer",
    dependencies: [
        "HydrangeaRuntime", "HydrangeaWorkspaces", "HydrangeaProtocol", "HydrangeaPluginKit",
        .product(
            name: "NIOCore", package: "swift-nio",
            condition: .when(platforms: [.macOS, .linux, .windows])),
    ])

let toolServerTestsTarget: Target = .testTarget(
    name: "HydrangeaToolServerTests",
    dependencies: [
        "HydrangeaToolServer", "HydrangeaPluginKit", "HydrangeaRuntime", "HydrangeaWorkspaces",
        "HydrangeaProtocol",
    ])

// The bundled Public Suffix List snapshot (MPL-2.0; see its README and LICENSE): one generated
// string literal and nothing else, kept in its own unit so the licence boundary is a directory.
// Used only inside HydrangeaVault, so it has no library product. No `resources:`: the snapshot is
// source, which avoids resource-bundle work on Linux.
let publicSuffixDataTarget: Target = .target(
    name: "HydrangeaPublicSuffixData",
    exclude: ["LICENSE", "README.md"])

// The credential vault's local half (hydrangea/docs/HYDRANGEA_CREDENTIAL_VAULT_PLAN.md §3.2, §3.4;
// Track V wave V1): the canonical entry model and codec, bindings and origin matching over the
// bundled suffix list, the grant evaluator and a minimal entry store over EnumerableSecretStore.
// Nothing in it crosses the mesh. Its golden corpus is hydrangea/fixtures/vault-entry/v1.
let vaultTarget: Target = .target(
    name: "HydrangeaVault",
    dependencies: [
        "HydrangeaProtocol", "HydrangeaMesh", "HydrangeaPublicSuffixData",
        .product(
            name: "Crypto", package: "swift-crypto",
            condition: .when(platforms: [.linux, .windows])),
    ])

let vaultTestsTarget: Target = .testTarget(
    name: "HydrangeaVaultTests",
    dependencies: [
        "HydrangeaVault", "HydrangeaMesh", "HydrangeaProtocol",
        // V3 P3's broker tests run against P4's fake executor.
        "HydrangeaVaultExecutorConformance",
    ])

// The executor conformance suite and the fake executor (vault plan §6.2.4 P4, §8 item 7): the one
// executor-side piece of the vault that is SDK API, so an agent product's executor can be run
// against it. A library product; it depends on the vault and the protocol only.
let vaultExecutorConformanceTarget: Target = .target(
    name: "HydrangeaVaultExecutorConformance",
    dependencies: ["HydrangeaVault", "HydrangeaProtocol"])

let vaultExecutorConformanceTestsTarget: Target = .testTarget(
    name: "HydrangeaVaultExecutorConformanceTests",
    dependencies: [
        "HydrangeaVaultExecutorConformance", "HydrangeaVault", "HydrangeaMesh", "HydrangeaProtocol",
    ])

// The three agent tools of the credential vault (vault plan §3.4, §6.2.4 P5): `credentials_list`,
// `credentials_fill` and `credentials_request_operator`, served as ordinary `HostTool`s over the
// fill broker. An internal target with no library product: it exists so that HydrangeaToolServer
// does not come to depend on the mesh (HydrangeaVault depends on HydrangeaMesh). A host that
// serves the tools (hydrangead from V4) links it and registers `VaultHostTools.make`.
let vaultToolsTarget: Target = .target(
    name: "HydrangeaVaultTools",
    dependencies: ["HydrangeaVault", "HydrangeaToolServer", "HydrangeaRuntime", "HydrangeaProtocol"])

let vaultToolsTestsTarget: Target = .testTarget(
    name: "HydrangeaVaultToolsTests",
    dependencies: [
        "HydrangeaVaultTools", "HydrangeaVaultExecutorConformance", "HydrangeaVault",
        "HydrangeaToolServer", "HydrangeaRuntime", "HydrangeaMesh", "HydrangeaProtocol",
    ])

// The daemon's local control protocol v1 (platform plan D1 slice 2): its CBOR-envelope messages,
// framing and a Unix-socket client, on HydrangeaProtocol alone so a client links no daemon code.
// Its corpus is hydrangea/fixtures/hydrangead-control/v1.
let hydrangeadControlTarget: Target = .target(
    name: "HydrangeadControl",
    dependencies: ["HydrangeaProtocol"])

let hydrangeadControlTestsTarget: Target = .testTarget(
    name: "HydrangeadControlTests",
    dependencies: ["HydrangeadControl", "HydrangeaProtocol"])

// hydrangead's testable core (platform plan D1): its WorkspaceHost, runtime host, plugin registry,
// headless node delegates, the --check report and the local control socket. Linux first: the
// ladder probe is HydrangeaWorkspacesLinux, an empty module elsewhere.
let hydrangeadCoreTarget: Target = .target(
    name: "HydrangeadCore",
    dependencies: [
        "HydrangeaToolServer", "HydrangeaWorkspaceRuntime", "HydrangeaWorkspacesLinux",
        "HydrangeaWorkspaces", "HydrangeaRuntime", "HydrangeaNode", "HydrangeaCore",
        "HydrangeaContinuity", "HydrangeaPluginKit", "HydrangeaProtocol", "HydrangeadControl",
        "HydrangeaPluginClaude", "HydrangeaPluginCodex", "HydrangeaPluginGrok",
        "HydrangeaPluginACP", "HydrangeaHostSafety",
    ])

let hydrangeadCoreTestsTarget: Target = .testTarget(
    name: "HydrangeadCoreTests",
    dependencies: [
        "HydrangeadCore", "HydrangeaToolServer", "HydrangeaWorkspaceRuntime",
        "HydrangeaWorkspacesLinux", "HydrangeaWorkspaces", "HydrangeaRuntime", "HydrangeaProtocol",
        "HydrangeadControl",
    ])

// The daemon executable: argument parsing over HydrangeadCore.
let hydrangeadTarget: Target = .executableTarget(
    name: "hydrangead",
    dependencies: ["HydrangeadCore", "HydrangeadControl"])

// The wire benchmark (OPT-1.1's measurement; hydrangea/Benchmarks/HydrangeaWireBench/): CBOR
// encode/decode over the ABI fixture corpus, allocations and copies on the seal path, Noise
// throughput, ping latency under a bulk transfer on a rate-limited in-memory link pair, and
// fan-out. A tool, not product code: nothing links it and it declares no SDK surface. It reads the
// package's `package` API, and HydrangeaTestSupport for the in-memory host bridge the loopback
// tests use. Run it in a RELEASE build (`swift build -c release --product hydrangea-wire-bench`);
// debug numbers are meaningless, and the tool says so.
//
// Two targets share the folder, each with its own files: the scenario code is a library (what the
// smoke test links), and the executable is `main.swift` alone, which holds the allocation probe.
// On Linux the probe defines `malloc` and `free`, names the compiler reserves for the runtime; they
// must live in the executable only, because the package's single test binary links every test
// target's dependencies.
let wireBenchSupport: [Target.Dependency] = [
    "HydrangeaProtocol", "HydrangeaMesh", "HydrangeaCore", "HydrangeaTestSupport",
    .product(
        name: "NIOCore", package: "swift-nio",
        condition: .when(platforms: [.macOS, .linux, .windows])),
    // The AEAD floor scenario times the bare ChaChaPoly call (CryptoKit on Darwin).
    .product(
        name: "Crypto", package: "swift-crypto",
        condition: .when(platforms: [.linux, .windows])),
]

let wireBenchScenariosTarget: Target = .target(
    name: "HydrangeaWireBenchScenarios",
    dependencies: wireBenchSupport,
    path: "Benchmarks/HydrangeaWireBench",
    exclude: ["main.swift"],
    swiftSettings: [.swiftLanguageMode(.v5)])

let wireBenchTarget: Target = .executableTarget(
    name: "HydrangeaWireBench",
    dependencies: ["HydrangeaWireBenchScenarios"],
    path: "Benchmarks/HydrangeaWireBench",
    exclude: [
        "AllocProbe.swift", "Corpus.swift", "Harness.swift", "Output.swift", "PacedLink.swift",
        "ScenariosCodec.swift", "ScenariosFanOut.swift", "ScenariosLatency.swift",
        "ScenariosNoise.swift",
    ],
    swiftSettings: [.swiftLanguageMode(.v5)])

// The benchmark's own smoke test: `@testable import`s the scenario library and runs the whole
// program in-process with `--quick --json`, checking the shape of what it reports. A separate
// target (not HydrangeaProtocolTests) so that filtered runs of the protocol tests do not build the
// mesh. Not declared in the protocol-only (Windows) leg.
let wireBenchTestsTarget: Target = .testTarget(
    name: "HydrangeaWireBenchTests",
    dependencies: ["HydrangeaWireBenchScenarios"])

let allProducts: [Product] = [
    .library(name: "HydrangeaProtocol", targets: ["HydrangeaProtocol"]),
    .library(name: "HydrangeaTailnet", targets: ["HydrangeaTailnet"]),
    .library(name: "HydrangeaMesh", targets: ["HydrangeaMesh"]),
    .library(name: "HydrangeaCore", targets: ["HydrangeaCore"]),
    .library(name: "HydrangeaMirror", targets: ["HydrangeaMirror"]),
    .library(name: "HydrangeaContinuity", targets: ["HydrangeaContinuity"]),
    .library(name: "HydrangeaConvergence", targets: ["HydrangeaConvergence"]),
    .library(name: "HydrangeaTransfer", targets: ["HydrangeaTransfer"]),
    .library(name: "HydrangeaNode", targets: ["HydrangeaNode"]),
    .library(name: "HydrangeaTrace", targets: ["HydrangeaTrace"]),
    .library(name: "HydrangeaRemoteProjection", targets: ["HydrangeaRemoteProjection"]),
    .library(name: "HydrangeaProjectionStore", targets: ["HydrangeaProjectionStore"]),
    .library(name: "HydrangeaRuntime", targets: ["HydrangeaRuntime"]),
    .library(name: "HydrangeaWorkspaces", targets: ["HydrangeaWorkspaces"]),
    .library(name: "HydrangeaWorkspaceRuntime", targets: ["HydrangeaWorkspaceRuntime"]),
    .library(name: "HydrangeaWorkspacesMDM", targets: ["HydrangeaWorkspacesMDM"]),
    .library(name: "HydrangeaWorkspacesLinux", targets: ["HydrangeaWorkspacesLinux"]),
    .library(name: "HydrangeaWorkspacesDarwin", targets: ["HydrangeaWorkspacesDarwin"]),
    .library(name: "HydrangeaPluginKit", targets: ["HydrangeaPluginKit"]),
    .library(name: "HydrangeaPluginCodex", targets: ["HydrangeaPluginCodex"]),
    .library(name: "HydrangeaPluginACP", targets: ["HydrangeaPluginACP"]),
    .library(name: "HydrangeaPluginGrok", targets: ["HydrangeaPluginGrok"]),
    .library(name: "HydrangeaPluginClaude", targets: ["HydrangeaPluginClaude"]),
    .library(name: "HydrangeaHostSensing", targets: ["HydrangeaHostSensing"]),
    .library(name: "HydrangeaToolServer", targets: ["HydrangeaToolServer"]),
    .library(name: "HydrangeadCore", targets: ["HydrangeadCore"]),
    .library(name: "HydrangeadControl", targets: ["HydrangeadControl"]),
    .library(name: "HydrangeaVault", targets: ["HydrangeaVault"]),
    .library(name: "HydrangeaVaultExecutorConformance", targets: ["HydrangeaVaultExecutorConformance"]),
    // Internal: not SDK surface (see `hostSafetyTarget`); for the embedding app's SPI import only.
    .library(name: "HydrangeaHostSafety", targets: ["HydrangeaHostSafety"]),
    .executable(name: "hydrangead", targets: ["hydrangead"]),
    // The wire benchmark (see `wireBenchTarget`); a tool, never linked by a production target.
    .executable(name: "hydrangea-wire-bench", targets: ["HydrangeaWireBench"]),
    // Test-only fixtures (see `testSupportTarget`); never linked by a production target.
    .library(name: "HydrangeaTestSupport", targets: ["HydrangeaTestSupport"]),
]

let allTargets: [Target] = [
    protocolTarget,
    hostSafetyTarget,
    hostSafetyTestsTarget,
    tailnetTarget,
    hydrangeaTransferTarget,
    hydrangeaMeshTarget,
    hydrangeaCoreTarget,
    sqliteSystemLibraryTarget,
    hydrangeaMirrorTarget,
    hydrangeaContinuityTarget,
    hydrangeaConvergenceTarget,
    hydrangeaNodeTarget,
    hydrangeaTraceTarget,
    remoteProjectionTarget,
    projectionStoreTarget,
    runtimeTarget,
    workspacesTarget,
    workspaceRuntimeTarget,
    workspacesMDMTarget,
    workspacesLinuxTarget,
    workspacesDarwinTarget,
    pluginKitTarget,
    pluginCodexTarget,
    pluginACPTarget,
    pluginGrokTarget,
    pluginClaudeTarget,
    hostSensingTarget,
    testSupportTarget,
    protocolTestsTarget,
    hydrangeaTestsTarget,
    hydrangeaContinuityTestsTarget,
    hydrangeaConvergenceTestsTarget,
    hydrangeaMeshTestsTarget,
    hydrangeaNodeTestsTarget,
    hydrangeaTraceTestsTarget,
    hydrangeaMirrorTestsTarget,
    hydrangeaTransferTestsTarget,
    remoteProjectionTestsTarget,
    projectionStoreTestsTarget,
    runtimeTestsTarget,
    workspacesTestsTarget,
    workspaceRuntimeTestsTarget,
    workspacesMDMTestsTarget,
    workspacesLinuxTestsTarget,
    workspacesDarwinTestsTarget,
    pluginKitTestsTarget,
    pluginCodexTestsTarget,
    pluginACPTestsTarget,
    pluginGrokTestsTarget,
    pluginClaudeTestsTarget,
    hostSensingTestsTarget,
    toolServerTarget,
    toolServerTestsTarget,
    hydrangeadCoreTarget,
    hydrangeadCoreTestsTarget,
    hydrangeadTarget,
    wireBenchScenariosTarget,
    wireBenchTarget,
    wireBenchTestsTarget,
    hydrangeadControlTarget,
    hydrangeadControlTestsTarget,
    publicSuffixDataTarget,
    vaultTarget,
    vaultTestsTarget,
    vaultExecutorConformanceTarget,
    vaultExecutorConformanceTestsTarget,
    vaultToolsTarget,
    vaultToolsTestsTarget,
] + (tailscaleKitAvailable
    ? [.binaryTarget(
        name: "TailscaleKit",
        path: "third_party/TailscaleKit/TailscaleKit.xcframework")]
    : [])

let package = Package(
    name: "Hydrangea",
    platforms: [.macOS("27.0"), .iOS("18.1")],
    products: protocolOnly
        ? [.library(name: "HydrangeaProtocol", targets: ["HydrangeaProtocol"])]
        : allProducts,
    dependencies: [
        .package(url: "https://github.com/apple/swift-crypto.git", from: "3.0.0"),
        // X.509 issuance and the DER layer under HydrangeaWorkspacesMDM; the monorepo pins the same.
        .package(url: "https://github.com/apple/swift-certificates.git", from: "1.19.0"),
        .package(url: "https://github.com/apple/swift-asn1.git", from: "1.7.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.101.3"),
        .package(
            url: "https://github.com/Joannis/swift-nio-ssl.git",
            revision: "bc3bd90098701c6c1d7aa6275b6911860fe9d439"),
        // The vendored Containerization (third_party/containerization/PATCHES.md), for the Linux
        // microVM engine (HydrangeaWorkspacesLinux, Linux-conditioned). It reaches the upstream
        // swift-nio-ssl URL, so SwiftPM warns "Conflicting identity for swift-nio-ssl"; the fork
        // above wins, as in the monorepo root.
        .package(path: "third_party/containerization"),
    ],
    targets: protocolOnly ? [protocolTarget, protocolTestsTarget] : allTargets
)

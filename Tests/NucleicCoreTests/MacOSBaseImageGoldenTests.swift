#if os(macOS)
import CryptoKit
import Foundation
import HydrangeaWorkspacesMDM
import Testing

@testable import NucleicCore
// The VM engine and its base pipeline (the D4+M3 move): their internal helpers under test.
@testable import HydrangeaWorkspacesDarwin

/// Nucleic's half of the macOS base-image golden corpus (`hydrangea/fixtures/macos-base/v1/`,
/// hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.2). The SDK's `MacOSBaseGoldenCorpusTests`
/// renders every MDM file from the corpus's `branding.json` and must reproduce the bytes captured
/// before the module moved (C1 M1); this suite pins that the app's branding *is* that file, that the
/// branding the engine passes explicitly renders the same bytes, the base stamp and package inputs,
/// and (C1 M2) the rest of the pipeline's choices: the provisioner scripts, the package installer,
/// the policy and quiet-notification payloads, the consent-grant targets and the shipped resources.
///
/// The M2 files were captured from the code as it stood before M2 changed it (the package installer
/// from the unmodified `MacVMPackage.installShell(forIDs:)` with two synthetic catalog entries).
///
/// The base stamp matters most: `reprovisionStaleBaseImagesIfNeeded` rebuilds any base whose
/// recorded recipe differs from the current one, so a changed number here re-provisions (and
/// re-enrolls) every user's base.
///
/// After an intentional change, regenerate the app-owned files with
///
///     NUCLEIC_UPDATE_MACOS_BASE_FIXTURES=1 swift test --filter MacOSBaseImageGoldenTests
///
/// then the SDK's (`HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES=1` in `hydrangea/`), and review the diff.
@Suite("macOS base image golden (C1 M1–M2)")
struct MacOSBaseImageGoldenTests {
    static let corpus: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()  // NucleicCoreTests
        .deletingLastPathComponent()  // Tests
        .deletingLastPathComponent()  // repo root
        .appendingPathComponent("hydrangea/fixtures/macos-base/v1", isDirectory: true)

    static var regenerate: Bool {
        ProcessInfo.processInfo.environment["NUCLEIC_UPDATE_MACOS_BASE_FIXTURES"] == "1"
    }

    /// The same fixed topic the SDK's corpus renders with.
    static let topicUUID = UUID(uuidString: "6F1A2B3C-4D5E-4F60-8172-8394A5B6C7D8")!

    static func encode<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }

    /// Compare `bytes` with the corpus file `name`, or rewrite it when regenerating.
    static func pin(_ bytes: Data, as name: String) throws {
        let url = corpus.appendingPathComponent(name)
        if regenerate {
            try bytes.write(to: url)
            return
        }
        let pinned = try Data(contentsOf: url)
        #expect(
            bytes == pinned,
            "\(name) differs from the corpus:\n\(String(decoding: bytes, as: UTF8.self))")
    }

    @Test func theAppsBrandingIsTheCorpusBranding() throws {
        try Self.pin(Self.encode(MacOSBaseImageBranding.nucleic), as: "branding.json")
        let decoded = try JSONDecoder().decode(
            MacOSBaseImageBranding.self,
            from: Data(contentsOf: Self.corpus.appendingPathComponent("branding.json")))
        #expect(decoded == .nucleic)
    }

    /// The branding the engine passes explicitly since M2 (the pre-move entry points that defaulted
    /// to it are gone from the shim) is Nucleic's and renders the corpus bytes.
    @Test func theEnginesExplicitBrandingRendersTheCorpus() throws {
        #expect(MacVMEngine.baseImageBranding == .nucleic)
        let branding = MacVMEngine.baseImageBranding
        let config = MDMConfiguration.generate(branding: branding, topicUUID: Self.topicUUID)
        try Self.pin(Self.encode(config), as: "mdm-configuration.json")
        #expect(MDMConfiguration.generate(branding: branding, port: 9443).port == 9443)

        let names = try JSONDecoder().decode(
            [String: String].self,
            from: Data(contentsOf: Self.corpus.appendingPathComponent("artifact-file-names.json")))
        #expect(branding.artifactFileNames.caCertificate == names["caCertificate"])
        #expect(branding.artifactFileNames.enrollmentProfile == names["enrollmentProfile"])
        #expect(branding.artifactFileNames.enrollScript == names["enrollScript"])
        #expect(branding.artifactFileNames.deviceIdentityPKCS12 == names["deviceIdentityPKCS12"])

        let controller = try MDMServerController.makeFresh(branding: branding, config: config)
        #expect(controller.branding == .nucleic)
        #expect(controller.artifactFileNames == branding.artifactFileNames)
        let script = try Data(contentsOf: Self.corpus.appendingPathComponent("mdm-enroll.sh"))
        #expect(Data(controller.enrollScript().utf8) == script)
        let open = try String(
            contentsOf: Self.corpus.appendingPathComponent("open-enrollment-profile-command.txt"),
            encoding: .utf8)
        #expect(
            controller.openEnrollmentProfileCommand(
                guestShareDirectory: "/Volumes/My Shared Files/mdm") + "\n" == open)
    }

    struct BaseStamp: Codable, Equatable {
        var macOSProvisioningRecipe: Int
        var linuxProvisioningRecipe: Int
    }

    #if arch(arm64)
    /// The recipe numbers every existing base was sealed with. Unchanged by the move, so no base
    /// is rebuilt or re-enrolled because of it.
    @Test func theBaseStampIsUnchanged() throws {
        try Self.pin(
            Self.encode(BaseStamp(
                macOSProvisioningRecipe: MacVMEngine.macOSProvisioningRecipe,
                linuxProvisioningRecipe: MacVMEngine.linuxProvisioningRecipe)),
            as: "base-stamp.json")
    }
    #endif

    struct CatalogEntry: Codable, Equatable {
        var id: String
        var name: String
        var summary: String
        var available: Bool
        var installable: Bool
        var unavailableNote: String?
        var installScript: String?
    }

    /// The common-package catalog the user selects from, and the installer the pipeline stages for a
    /// selection, headed by the branding's `packageInstallerHeader` (C1 M2).
    @Test func thePackageSelectionInputsAreUnchanged() throws {
        try Self.pin(
            Self.encode(MacVMPackage.catalog.map {
                CatalogEntry(
                    id: $0.id, name: $0.name, summary: $0.summary, available: $0.available,
                    installable: $0.isInstallable, unavailableNote: $0.unavailableNote,
                    installScript: $0.installScript)
            }),
            as: "common-packages.json")

        // The catalog has no installable entry today, so the installer is pinned over two synthetic
        // packages (the captured file came from the pre-M2 `installShell(forIDs:)` with the same two
        // entries added to its catalog).
        let packages = [
            MacOSBasePackage(
                id: "golden-alpha", name: "Golden Alpha", installScript: "  /usr/bin/true\n  echo alpha"),
            MacOSBasePackage(id: "golden-beta", name: "Golden Beta", installScript: "  /bin/echo beta"),
        ]
        let installer = try #require(MacVMPackage.installShell(
            for: packages, header: MacVMEngine.baseImageBranding.packageInstallerHeader))
        try Self.pin(Self.text(installer), as: "package-installer.sh")
        #expect(MacVMPackage.installShell(for: [], header: "#") == nil)
        #expect(MacVMPackage.installShell(forIDs: MacVMPackage.catalog.map(\.id)) == nil)
    }

    // MARK: - The rest of the pipeline's choices (C1 M2)

    static func text(_ string: String) -> Data { Data(string.utf8) }

    static var repoRoot: URL {
        corpus.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    #if arch(arm64)
    /// The scripts the host types or stages into the guest for the two HID-driven provisioning boots,
    /// and the LaunchAgent written when an agent build ships none, for a fixed account name.
    @Test func theProvisionerScriptsAreUnchanged() throws {
        try Self.pin(
            Self.text(MacVMEngine.provisionBootstrapScript(
                user: "agent", mountTag: nil, guest: .nucleic)),
            as: "provision-bootstrap.sh")
        try Self.pin(
            Self.text(MacVMEngine.provisionBootstrapScript(
                user: "agent", mountTag: VMGuestBranding.nucleic.macOSMountTag(index: 0),
                guest: .nucleic)),
            as: "provision-bootstrap-remount.sh")
        try Self.pin(
            Self.text(MacVMEngine.minimalAgentBootstrapScript(
                user: "agent", guest: .nucleic, branding: MacVMEngine.baseImageBranding)),
            as: "minimal-agent-bootstrap.sh")
        try Self.pin(
            Self.text(
                MacVMEngine.minimalAgentLaunchAgentPlist(VMGuestBranding.nucleic.agent) + "\n"),
            as: "minimal-agent-launch-agent.plist")
        try Self.pin(
            Self.encode([
                "baseMinimalAgentSurfaceName": MacVMEngine.baseMinimalAgentSurfaceName,
                "baseProvisionSurfaceName": MacVMEngine.baseProvisionSurfaceName,
                "bootstrapScriptName": MacVMEngine.bootstrapScriptName(.nucleic),
                // The staged CA root's name (`minimalAgentCACertName` before M2 read the branding).
                "minimalAgentCACertName": MacVMEngine.baseImageBranding.artifactFileNames.caCertificate,
                "minimalAgentTrustSettingsName":
                    MacVMEngine.minimalAgentTrustSettingsName(.nucleic),
                "provisionMountPoint": VMGuestBranding.nucleic.provisionMountPoint,
                "provisionShareName": VMGuestBranding.nucleic.provisionShareName,
            ]),
            as: "provisioner-names.json")
    }

    struct ConsentGrantTargets: Codable, Equatable {
        var approvalLexicon: [String]
        var builtInMDMPolicyProfileNames: [String]
        var consentShareName: String
        var deviceManagementPaneCandidates: [String]
        var enrollmentProfileDisplayName: String
        var enrollmentProfileKeyword: String
        var passwordPlaceholders: [String]
        var policyGrantServices: [String]
        var recoveryLexicon: [String]
        var surfaceNames: [String]
    }

    /// What the OCR approval and consent loops look for on screen, and what they grant.
    @Test func theConsentGrantTargetsAreUnchanged() throws {
        let branding = MacVMEngine.baseImageBranding
        try Self.pin(
            Self.encode(ConsentGrantTargets(
                approvalLexicon: MacVMEngine.approvalLexicon(branding).sorted(),
                builtInMDMPolicyProfileNames: MacVMEngine.builtInMDMPolicyProfileNames(.nucleic),
                consentShareName: MacVMEngine.consentShareName(.nucleic),
                deviceManagementPaneCandidates: MacVMEngine.deviceManagementPaneCandidates,
                enrollmentProfileDisplayName: MacVMEngine.ProfileTarget.enrollment(branding)
                    .displayName,
                enrollmentProfileKeyword: MacVMEngine.ProfileTarget.enrollment(branding)
                    .keyword,
                passwordPlaceholders: MacVMEngine.passwordPlaceholders,
                policyGrantServices: MacVMEngine.policyGrantServices,
                recoveryLexicon: MacVMEngine.recoveryLexicon.sorted(),
                surfaceNames: [
                    MacVMEngine.baseConsentSurfaceName, MacVMEngine.basePolicyGrantsSurfaceName,
                    MacVMEngine.baseRecoverySurfaceName,
                ])),
            as: "consent-grant-targets.json")

        // The review sheet's enrollment context is the branding's, not a literal: a sheet naming
        // another product's management payload is recognized only under that product's branding.
        var other = MacVMEngine.baseImageBranding
        other.organization = "Acme"
        other.payloadDisplayNames.management = "Acme Device Management"
        let enroll = CGRect(x: 0.6, y: 0.1, width: 0.1, height: 0.04)
        let sheet: [(text: String, box: CGRect)] = [
            (text: "Acme Device Management", box: CGRect(x: 0.2, y: 0.6, width: 0.4, height: 0.04)),
            (text: "Enroll", box: enroll),
        ]
        #expect(MacVMEngine.uamdmApprovalAction(in: sheet, branding: other) == .install(enroll))
        #expect(MacVMEngine.uamdmApprovalAction(
            in: sheet, branding: MacVMEngine.baseImageBranding) != .install(enroll))
    }

    struct PPPCGrant: Codable, Equatable {
        var service: String
        var identifier: String
        var identifierType: String
        var codeRequirement: String
        var authorization: String
    }

    struct PPPCProfile: Codable, Equatable {
        var payloadIdentifier: String
        var grants: [PPPCGrant]
    }

    /// The policy profiles Mode A queues — the agent's PPPC grant (rewritten to a fixed designated
    /// requirement) and the quiet-notification profile (passed through unchanged) — and the body
    /// that runs the quiet-notification seal script.
    @Test func thePolicyAndQuietNotificationPayloadsAreUnchanged() throws {
        let urls = try #require(MacVMEngine.builtInMDMPolicyProfileURLs(
            in: MacVMEngine.nucleicMDMPolicyProfileDirectories(
                bundleResourceURL: nil, devRepoRoot: Self.repoRoot),
            guest: .nucleic))
        let profiles = try MacVMEngine.policyProfiles(
            urls.map { try Data(contentsOf: $0) },
            agentCodeRequirement: #"identifier "golden.agent" and anchor apple generic"#,
            agentBundleIdentifier: VMGuestBranding.nucleic.agent.bundleIdentifier)
        #expect(profiles.count == 2)
        // The PPPC rewrite re-serializes the plist, so its bytes are the serializer's; what the
        // pipeline chooses is the entries, pinned as JSON.
        let root = try #require(
            PropertyListSerialization.propertyList(from: profiles[0], format: nil)
                as? [String: Any])
        var grants: [PPPCGrant] = []
        for payload in root["PayloadContent"] as? [[String: Any]] ?? [] {
            for (service, entries) in (payload["Services"] as? [String: Any] ?? [:])
                .sorted(by: { $0.key < $1.key })
            {
                for entry in entries as? [[String: Any]] ?? [] {
                    grants.append(PPPCGrant(
                        service: service,
                        identifier: entry["Identifier"] as? String ?? "",
                        identifierType: entry["IdentifierType"] as? String ?? "",
                        codeRequirement: entry["CodeRequirement"] as? String ?? "",
                        authorization: entry["Authorization"] as? String ?? ""))
                }
            }
        }
        try Self.pin(
            Self.encode(PPPCProfile(
                payloadIdentifier: root["PayloadIdentifier"] as? String ?? "", grants: grants)),
            as: "mdm-policy-vmagent-pppc.json")
        // The quiet-notification profile carries no PPPC payload, so it is queued byte for byte.
        #expect(profiles[1] == (try Data(contentsOf: urls[1])))
        try Self.pin(profiles[1], as: "quiet-notifications.mobileconfig")
        try Self.pin(
            Self.text(MacVMEngine.quietNotificationsRemoteBody(scriptBase64: "QUJD") + "\n"),
            as: "quiet-notifications-remote-body.txt")
    }
    #endif

    /// The guest-side scripts the pipeline ships as resources, by digest: a change to any of them is
    /// a change to every new base and must be a deliberate regeneration.
    @Test func thePipelineResourcesAreUnchanged() throws {
        let resources = [
            "scripts/macos-notification-fix/nucleic-suppress-notifications.mobileconfig",
            "scripts/macos-notification-fix/nucleic-vmagent-fda.mobileconfig",
            "scripts/macvm-policy-grants.sh",
            "scripts/macvm-quiet-notifications.sh",
            "scripts/provision-macos-guest.sh",
        ]
        var digests: [String: String] = [:]
        for path in resources {
            let data = try Data(contentsOf: Self.repoRoot.appendingPathComponent(path))
            digests[path] = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        }
        try Self.pin(Self.encode(digests), as: "pipeline-resources.json")
    }
}
#endif

// The app's MDM module is now the SDK's `HydrangeaWorkspacesMDM` (hydrangea/docs/
// HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3, slice M1). This shim re-exports it, holds Nucleic's branding,
// and keeps the pre-move entry points — the ones that defaulted to Nucleic's strings — so the app's
// MDM glue (`MacVMEngine+MDM` and friends) and `mdm-spike` compile unchanged until M2 passes the
// branding explicitly. Removed in X1.
@_exported import HydrangeaWorkspacesMDM
import Foundation
import HydrangeaWorkspaces

extension MacOSBaseImageBranding {
    /// Nucleic's strings, byte for byte what the app wrote before the move. Pinned by
    /// `hydrangea/fixtures/macos-base/v1/branding.json` (`MacOSBaseImageGoldenTests`); changing any
    /// of them changes what every new base's guest is given, and the enrollment-profile fields
    /// would no longer match an enrolled base.
    public static let nucleic = MacOSBaseImageBranding(
        mdmServerDNSName: "mdm.nucleic.internal",
        mdmPort: 8443,
        organization: "Nucleic",
        deviceName: "Nucleic macOS Guest",
        rootCACommonName: "Nucleic MDM Root CA",
        signingCommonName: "Nucleic Profile Signing",
        deviceIdentityCommonName: "Nucleic Managed Device",
        enrollmentProfileIdentifier: "xyz.blakeslee.nucleic.mdm.enroll",
        enrollmentProfileDescription:
            "Enrolls this macOS guest in the local Nucleic MDM so it can receive privacy "
            + "(PPPC/FDA) and notification-policy profiles with SIP enabled.",
        payloadDisplayNames: PayloadDisplayNames(
            profile: "Nucleic MDM Enrollment",
            rootCertificate: "Nucleic MDM Root CA",
            deviceIdentity: "Nucleic Device Identity",
            management: "Nucleic Device Management"),
        pkcs12FriendlyName: "Nucleic Device Identity",
        artifactFileNames: ArtifactFileNames(
            caCertificate: "nucleic-mdm-ca.cer",
            enrollmentProfile: "nucleic-mdm-enroll.mobileconfig",
            enrollScript: "mdm-enroll.sh",
            deviceIdentityPKCS12: "nucleic-device.p12"),
        enrollScriptHeader:
            "# Nucleic MDM enroll — staged + run by provisioning (docs/MACOS_VM_MDM.md §4). "
            + "Console user,",
        packageInstallerHeader:
            "# Nucleic common-package installer (generated from Settings → Common packages)")
}

/// The server's pre-move name.
public typealias NucleicMDMServer = MDMServer

extension MDMConfiguration {
    /// A fresh configuration with a random topic, defaulting to Nucleic's branding.
    public static func generate(
        serverDNSName: String = MacOSBaseImageBranding.nucleic.mdmServerDNSName,
        port: Int = MacOSBaseImageBranding.nucleic.mdmPort,
        organization: String = MacOSBaseImageBranding.nucleic.organization,
        deviceName: String = MacOSBaseImageBranding.nucleic.deviceName,
        topicUUID: UUID = UUID()
    ) -> MDMConfiguration {
        MDMConfiguration(
            serverDNSName: serverDNSName, port: port, topic: topic(for: topicUUID),
            organization: organization, deviceName: deviceName)
    }
}

extension MDMServerController {
    /// Nucleic's staged-artifact file names.
    public enum Artifact {
        public static let caCert = MacOSBaseImageBranding.nucleic.artifactFileNames.caCertificate
        public static let profile =
            MacOSBaseImageBranding.nucleic.artifactFileNames.enrollmentProfile
        public static let enrollScript =
            MacOSBaseImageBranding.nucleic.artifactFileNames.enrollScript
    }

    /// A controller with a fresh CA and identity under Nucleic's branding.
    public static func makeFresh(
        config: MDMConfiguration = .generate(), now: Date = Date()
    ) throws -> MDMServerController {
        try makeFresh(branding: .nucleic, config: config, now: now)
    }

    /// Restore a base's persisted controller under Nucleic's branding.
    public static func loadPersistedState(
        from url: URL, queue: MDMCommandQueue = MDMCommandQueue()
    ) throws -> MDMServerController {
        try loadPersistedState(from: url, branding: .nucleic, queue: queue)
    }
}

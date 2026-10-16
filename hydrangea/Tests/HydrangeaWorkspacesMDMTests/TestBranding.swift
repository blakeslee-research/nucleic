import HydrangeaWorkspaces

extension MacOSBaseImageBranding {
    /// Neutral branding for the unit tests. The embedding app's real value is pinned separately, by
    /// the golden corpus (`MacOSBaseGoldenCorpusTests`).
    static let testFixture = MacOSBaseImageBranding(
        mdmServerDNSName: "mdm.example.internal",
        mdmPort: 8443,
        organization: "Example",
        deviceName: "Example macOS Guest",
        rootCACommonName: "Example MDM Root CA",
        signingCommonName: "Example Profile Signing",
        deviceIdentityCommonName: "Example Managed Device",
        enrollmentProfileIdentifier: "com.example.mdm.enroll",
        enrollmentProfileDescription: "Enrolls this macOS guest in the example MDM.",
        payloadDisplayNames: PayloadDisplayNames(
            profile: "Example MDM Enrollment", rootCertificate: "Example MDM Root CA",
            deviceIdentity: "Example Device Identity", management: "Example Device Management"),
        pkcs12FriendlyName: "Example Device Identity",
        artifactFileNames: ArtifactFileNames(
            caCertificate: "example-mdm-ca.cer",
            enrollmentProfile: "example-mdm-enroll.mobileconfig",
            enrollScript: "mdm-enroll.sh",
            deviceIdentityPKCS12: "example-device.p12"),
        enrollScriptHeader: "# Example MDM enroll — staged + run by provisioning. Console user,",
        packageInstallerHeader: "# Example common-package installer")
}

# macOS base-image golden corpus, v1

Every byte the macOS base-image pipeline *chooses*, pinned so that moving the pipeline into the SDK
(hydrangea/docs/HYDRANGEA_WORKSPACES_C1_PLAN.md §2.3.2, slices M1–M3) cannot change what a guest is
given. A macOS image itself is not bit-reproducible (the installer stamps dates and UUIDs), so the
guarantee is on the pipeline's inputs and outputs, not on a disk image.

Captured 2026-10-15 from the app's `NucleicMDM` module **before** it moved (C1 M1), at
swift-certificates 1.19.3, swift-asn1 1.7.1 and swift-crypto 3.15.1.

## Files

| File | Pins | Owner test |
|---|---|---|
| `branding.json` | the embedding app's `MacOSBaseImageBranding` | app: `MacOSBaseImageGoldenTests` |
| `enrollment-profile.plist` | the enrollment `.mobileconfig`: payload types, identifiers, display names, file names, URLs, topic, pinning keys, organization, description | SDK: `MacOSBaseGoldenCorpusTests` |
| `certificates.json` | subjects, issuers, validity offsets, serial lengths, signature algorithm and extension shape of the root CA, profile-signing leaf, device identity (named and empty-CSR), and server TLS leaf; the PKCS#12 friendly names | SDK |
| `mdm-configuration.json` | the per-base `MDMConfiguration` (server name, port, topic shape, organization, device name) | SDK and app |
| `persisted-state.json` | the shape of `mdm-state.json`, which every enrolled base keeps beside its bundle | SDK |
| `mdm-enroll.sh` | the in-guest enroll script | SDK and app |
| `open-enrollment-profile-command.txt` | the guest command that opens the staged profile | SDK and app |
| `artifact-file-names.json` | the staged and payload file names | SDK and app |
| `admin-trust-settings.plist` | the admin trust-settings plist shape (issuer DER, serial, mod date, result) | SDK |
| `base-stamp.json` | the provisioning-recipe numbers bases are sealed with; a change re-provisions every base | app |
| `common-packages.json` | the optional-package catalog the user selects from | app |
| `provision-bootstrap.sh`, `provision-bootstrap-remount.sh` | the full-provisioning bootstrap the host types into the guest, without and with the space-free remount (account `agent`, tag `nucleic-mount-0`) | app (M2) |
| `minimal-agent-bootstrap.sh` | the pre-MDM minimal exec-agent bootstrap (account `agent`): sudo, hydrashell, the agent, CA trust | app (M2) |
| `minimal-agent-launch-agent.plist` | the agent LaunchAgent written when an agent build ships none | app (M2) |
| `provisioner-names.json` | the staged script, share, mount point, surface and trust-settings names | app (M2) |
| `package-installer.sh` | the common-package installer for two synthetic packages | app (M2) |
| `mdm-policy-vmagent-pppc.json` | the agent's PPPC grants after the designated-requirement rewrite (fixed requirement); JSON because the rewrite re-serializes the plist | app (M2) |
| `quiet-notifications.mobileconfig` | the quiet-notification policy profile Mode A queues (passed through unchanged) | app (M2) |
| `quiet-notifications-remote-body.txt` | the exec body that runs the quiet-notification seal script | app (M2) |
| `consent-grant-targets.json` | what the OCR approval, consent and recovery loops look for and grant: lexicons, pane ids, the enrollment row, TCC services, surface names | app (M2) |
| `pipeline-resources.json` | SHA-256 of the guest scripts and profiles the pipeline ships as resources | app (M2) |

The M2 files were rendered on Linux from the app's pre-M2 source text (HEAD `b2ddd6b96`): the
pure string functions and constants were extracted verbatim and compiled in a scratch program,
because the pipeline files are macOS-only and no macOS host was available. The same extraction
over the post-M2 sources rendered identical bytes. `package-installer.sh` came from the unmodified
`MacVMPackage.installShell(forIDs:)` with the two synthetic entries added to its catalog, because
the shipped catalog has no installable entry. The resource digests are of the committed files.

## Fixed inputs and normalization

The SDK test renders with a fixed clock (2026-01-01T00:00:00Z), fixed payload UUIDs
(`11111111-…`, `22222222-…`, `33333333-…`, `44444444-…` for profile, identity, MDM and root), the
topic UUID `6F1A2B3C-4D5E-4F60-8172-8394A5B6C7D8`, the guest share `/Volumes/My Shared Files/mdm`
and the gateway SAN `192.168.64.1`.

No key material is committed: the SDK is published through secret scanners, and a CA private key
here would trip them. The CA is generated fresh at the fixed clock, and the outputs that would carry
key-dependent bytes are normalized — the CA certificate, the PKCS#12 and its password become
`PLACEHOLDER:` values, the trust-settings fingerprint key is replaced, and certificates are pinned by
their chosen fields rather than their DER.

## Regenerating

Only after an intentional change, and review the diff as a change to every base's guest:

```sh
# app-owned files (macOS)
NUCLEIC_UPDATE_MACOS_BASE_FIXTURES=1 swift test --filter MacOSBaseImageGoldenTests
# SDK-owned files (from hydrangea/)
HYDRANGEA_UPDATE_MACOS_BASE_FIXTURES=1 swift test --filter MacOSBaseGoldenCorpusTests
```

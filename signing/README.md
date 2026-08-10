# Signing & distribution

How Nucleic is code-signed and shipped:

- **macOS** is distributed **directly** (not via the App Store): Developer-ID-signed,
  notarized, stapled **DMGs**, with in-app **Sparkle** auto-update per channel
  (canary / beta / rc / stable).
- **iOS** (`NucleicRemote`) goes through the **App Store**: archived, uploaded to App
  Store Connect, distributed as **TestFlight** betas/RCs and promoted to store releases.

Everything here uses the **paid team `L7UDTQ6F5W`**. (A leftover free-tier
`Apple Development: andrew@blakeslee.me` cert under team `X7ZT893MPV` may also be in the
keychain — it's unrelated to distribution and isn't used by any of this.)

---

## One-time setup

### 1. Certificates (in Xcode → Settings → Accounts → team `L7UDTQ6F5W` → Manage Certificates → +)

| Certificate                  | Used for                          |
| ---------------------------- | --------------------------------- |
| **Developer ID Application** | signing the macOS app + DMG       |
| **Apple Distribution**       | signing the iOS App Store build   |

(Optionally **Developer ID Installer** if you ever ship a `.pkg` instead of a DMG.)

> `com.apple.security.virtualization` is unrestricted and needs no provisioning profile. In
> contrast, Apple requires a provisioning profile to authorize `keychain-access-groups`. Register
> one explicit macOS App ID for each desktop release bundle ID, then create the corresponding
> Developer ID provisioning profiles. Keychain Sharing is represented by the checked-in entitlement;
> it is not a service selected while registering the App IDs. Save the untracked profiles as:
>
> - `signing/Nucleic_Desktop_Canary__Provisioning.provisionprofile`
> - `signing/Nucleic_Desktop_Beta__Provisioning.provisionprofile`
> - `signing/Nucleic_Desktop_RC__Provisioning.provisionprofile`
> - `signing/Nucleic_Desktop_Release__Provisioning.provisionprofile`
>
> Packaging automatically selects the profile matching the release channel. Set
> `NUCLEIC_PROVISIONING_PROFILE` only to override that selection. Packaging validates the team,
> exact bundle ID, and shared group before signing, then embeds the selected profile at
> `Contents/embedded.provisionprofile`. This is required so Nucleic can read its own data-protection-
> Keychain items silently across updates. `com.apple.vm.networking` remains deliberately absent.

### 2. App Store Connect API key (used by notarization **and** iOS upload)

App Store Connect → **Users and Access → Integrations → Keys** → generate a key with
**App Manager** access. Save three things:

- the `AuthKey_XXXX.p8` file (download once — it can't be re-downloaded),
- the **Key ID**,
- the **Issuer ID**.

Keep the `.p8` out of the repo (e.g. `~/.appstoreconnect/private_keys/`).

### 3. Notary credential (local convenience — wraps the key above)

```sh
xcrun notarytool store-credentials nucleic-notary \
  --key   ~/.appstoreconnect/private_keys/AuthKey_XXXX.p8 \
  --key-id   <KeyID> \
  --issuer   <IssuerID>
```

`scripts/notarize.sh` defaults to the profile `nucleic-notary`.

### 4. Sparkle update-signing key (macOS auto-update)

Generate the EdDSA key pair once with Sparkle's `generate_keys` (the private key lands in
your login keychain; the public key is printed). Commit the **public** half so packaging can
embed it:

```sh
generate_keys                                   # prints the public key; private key → keychain
echo '<the-printed-public-key>' > signing/sparkle_public_ed_key
```

`scripts/package-app.sh` reads `signing/sparkle_public_ed_key` and bakes it into canary/beta/rc/stable
builds as `SUPublicEDKey`. (Override per-build with `NUCLEIC_SPARKLE_PUB`.) The private key never
leaves the keychain; `generate_appcast` uses it to sign each update.

### 5. iOS App Store record

iOS ships two coexisting TestFlight channels (like the Mac's separate beta/canary apps), each a
distinct app record. Register **both** App IDs (Developer portal → Identifiers), plus the
widget-extension IDs nested under each, and create the matching **app records** in App Store Connect:

| channel | app bundle id                          | widget extension bundle id                    |
|---------|----------------------------------------|-----------------------------------------------|
| beta    | `xyz.blakeslee.nucleic-remote.beta`    | `xyz.blakeslee.nucleic-remote.beta.widgets`   |
| canary  | `xyz.blakeslee.nucleic-remote.canary`  | `xyz.blakeslee.nucleic-remote.canary.widgets` |

The bare `xyz.blakeslee.nucleic-remote` (+ `.widgets`) is the separate **stable** App Store record —
register/create it when you ship a store release, kept distinct so beta never shares stable's record.

Fill in the TestFlight test info before adding external testers (external groups need a one-time
Beta App Review). The canary can stay internal-only if you just want it for the dev team.

### 6. Update-hosting location (macOS appcast + DMGs)

Updates are hosted on **Cloudflare R2** behind a custom domain; the embedded feed URL defaults to

```
https://updates.nucleic.blakeslee.xyz
```

Provision once: create an R2 bucket `nucleic-updates` and attach the custom domain
`updates.nucleic.blakeslee.xyz` (R2 → bucket → Settings → Custom Domains). `release-macos.sh`
publishes each release there via `scripts/upload-r2.sh` (needs `wrangler login` or
`CLOUDFLARE_API_TOKEN` with R2 write). The GitHub release tagged `appcast` remains a documented
fallback origin.

Object layout — DMGs are foldered by channel for tidy download links; the appcast feeds stay at
the root (where each build's baked-in `SUFeedURL` points them):

```
appcast-beta.xml                  the Sparkle feed (root)
beta/Nucleic-Beta-<ver>.dmg       the download → updates.nucleic.blakeslee.xyz/beta/Nucleic-Beta-<ver>.dmg
beta/latest                       302 → newest beta DMG, via the cloud/nucleic-updates Worker
```

Retention is count-based per channel: the appcast and bucket keep only the newest **25 releases**.
On publish, `generate-appcast.sh` bounds the feed and `upload-r2.sh` deletes DMGs and deltas that
fell out of it before uploading the new release. The four root appcast objects remain indefinitely
because their URLs are embedded in shipped apps.

For a stable "always newest" link (website/docs), use `…/<channel>/latest` — deploy
`cloud/nucleic-updates` once (see `docs/CLOUD_INFRA.md` §1.1).

Override the base anytime with `NUCLEIC_FEED_BASE` — it must match between `package-app.sh`
(which bakes `SUFeedURL` in) and `generate-appcast.sh` (which writes the enclosure URLs). Because
`SUFeedURL` is baked into every shipped build permanently, keep this domain stable.

---

## Releasing

### macOS (per channel)

```sh
make release-canary      # or release-beta / release-rc / release-stable
```

Each runs `scripts/release-macos.sh <channel>`, which: builds → Developer-ID-signs the `.app`
→ notarizes + staples it → builds + signs the DMG → notarizes + staples the DMG → regenerates
the channel appcast (`dist/appcast-<channel>.xml`). Then **upload** the new DMG and the appcast
XML to the `appcast` GitHub release. Existing installs pick up the update via Sparkle; new users
download the DMG.

### iOS (TestFlight → App Store)

```sh
make ios-release-beta     # public beta → TestFlight (bundle …nucleic-remote.beta, "Nucleic Beta", beta icon — separate from stable), default minor bump
make ios-release-canary   # canary → TestFlight (bundle …nucleic-remote.canary, "Nucleic Canary", canary icon), default build bump
make ios-release          # alias for ios-release-beta
```

Both channels share `ios/VERSION` and archive + upload to App Store Connect. The build appears in
TestFlight after processing; assign it to a tester group, or submit for review to ship a store
release. Override the version bump with `BUMP=major|minor|patch|build`. `scripts/ios-release.sh
{beta|canary} --archive-only` builds the archive without uploading (then use Xcode Organizer).

**rsync gotcha (auto-handled):** Xcode's `exportArchive` IPA-packaging step runs the system
openrsync (`/usr/bin/rsync`) with Apple's `--extended-attributes` flag, but openrsync resolves its
copy "server" as `rsync` on `PATH`. If a Homebrew/samba rsync (e.g. `brew install rsync`, 3.4.x —
no `--extended-attributes`) is ahead on `PATH`, the export dies with `rsync: … --extended-attributes:
unknown option … Copy failed`. `ios-release.sh` works around this by pinning `rsync` to
`/usr/bin/rsync` for its xcodebuild subprocesses; if you invoke `xcodebuild -exportArchive` by hand
and hit "Copy failed", `brew unlink rsync` (or run with `/usr/bin` ahead on `PATH`).

---

## Credentials: local vs CI

The scripts read credentials from the environment, so the same commands work locally and in CI.

| Need                       | Local                                   | CI (env / secrets)                                   |
| -------------------------- | --------------------------------------- | ---------------------------------------------------- |
| Code-sign identity         | keychain (auto-detected)                | import the cert `.p12` into a keychain; `NUCLEIC_SIGN_ID` |
| Notarization               | stored profile `nucleic-notary`         | `NUCLEIC_ASC_KEY_PATH` / `NUCLEIC_ASC_KEY_ID` / `NUCLEIC_ASC_ISSUER_ID` |
| iOS upload                 | same API key                            | same three `NUCLEIC_ASC_*` vars                      |
| Sparkle signing            | private key in keychain                 | import it, or sign appcast on a trusted machine      |

Useful overrides: `NUCLEIC_SIGN_ID`, `NUCLEIC_VERSION`, `NUCLEIC_FEED_BASE`,
`NUCLEIC_NOTARY_PROFILE`, `NUCLEIC_NOTARIZE_APP`, `NUCLEIC_APPCAST`, `NUCLEIC_IOS_BUILD`.

CI runs on a **macOS runner** (signing + notarization need macOS tooling). The existing
`.github/workflows/*.yml` build Linux container images and don't sign anything — a release
workflow would be a separate macOS job calling these same scripts.

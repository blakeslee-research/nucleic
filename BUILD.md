# Build & deploy strategy

Nucleic ships on three **channels**, each fed by a dedicated **branch**. Code flows
in one direction only — `feature → dev → staging → main` — so nothing reaches a more
stable channel without passing through the one below it.

## Branches

| Branch    | Channel  | Merges **in** only from | Purpose                              |
| --------- | -------- | ----------------------- | ------------------------------------ |
| `dev`     | dev      | feature branches        | Day-to-day integration. Default target for all feature work. |
| `staging` | beta     | `dev`                   | Stabilized candidates for TestFlight. |
| `main`    | stable   | `staging`               | Shipping / production.               |

Rules:

- **Always merge feature work into `dev`** — never directly into `staging` or `main`.
- **`staging` only ever merges from `dev`.**
- **`main` only ever merges from `staging`.**

A change therefore reaches production as: `feature → dev → staging → main`.

## Channels & builds

The channel is chosen at build time by `NUCLEIC_CHANNEL`, which `Package.swift` reads
to set **both** the executable's product name (and hence the OS process name shown in
Activity Monitor / `ps`) and a compile-time define the app reads for its build
identity + warning banner.

| Channel  | `NUCLEIC_CHANNEL` | Process name    | Banner             | Build from | Command       |
| -------- | ----------------- | --------------- | ------------------ | ---------- | ------------- |
| dev      | `dev` (default)   | `nucleic-local` | red "Local Build"  | `dev`      | `make dev` / `make run` |
| beta     | `beta`            | `nucleic-tf`    | blue "TestFlight"  | `staging`  | `make beta`   |
| stable   | `stable`          | `nucleic`       | none               | `main`     | `make stable` |

The banner also shows the **commit the binary was built from** (embedded at build time
by the `EmbedGitCommit` prebuild plugin), so even a beta/stable build reports its exact
source revision.

### Building

```sh
make run      # build + launch the dev channel (nucleic-local)
make dev      # build the dev channel
make beta     # build the beta/TestFlight channel, release-optimized (nucleic-tf)
make stable   # build the stable/prod channel, release-optimized (nucleic)
make test     # run the test suite
```

Or directly:

```sh
NUCLEIC_CHANNEL=beta swift build -c release --build-system native --product nucleic-tf
```

`--build-system native` is required in this repo (iCloud + SwiftBuild codesign
workaround).

## Packaging `.app` bundles

The channels build as bare SwiftPM executables; `scripts/package-app.sh` wraps one in
a proper macOS `.app` (Info.plist, the SwiftPM resource bundles inside
`Contents/Resources`, ad-hoc code-signed so it launches locally). Output lands in
`dist/` (gitignored). The three channels produce distinct, coexisting apps:

| Channel | Make target      | App bundle          | Bundle ID                |
| ------- | ---------------- | ------------------- | ------------------------ |
| dev     | `make app-dev`   | `Nucleic Dev.app`   | `com.abkslm.nucleic.dev` |
| beta    | `make app-beta`  | `Nucleic Beta.app`  | `com.abkslm.nucleic.beta`|
| stable  | `make app-stable`| `Nucleic.app`       | `com.abkslm.nucleic`     |

`make apps` builds all three. The executable inside `Contents/MacOS` keeps the
channel's product name, so the process name (`nucleic` / `nucleic-tf` /
`nucleic-local`) is preserved when launched from the bundle.

Env overrides: `NUCLEIC_VERSION` sets `CFBundleShortVersionString` (default `0.1.0`);
`CFBundleVersion` is the commit count (`git rev-list --count HEAD`); `NUCLEIC_SIGN_ID`
sets the codesign identity (default `-`, ad-hoc). Drop an icon at
`Resources/AppIcon.icns` (or `Resources/AppIcon-<channel>.icns`) to have it bundled.

**Distribution beyond local** (Developer ID + notarization, or App Store / TestFlight
upload) is **not yet wired** — it needs an Apple Developer signing identity and, for
TestFlight, an App Store Connect app record + provisioning. Set `NUCLEIC_SIGN_ID` to a
real identity as the first step when that's set up.

## Releasing

1. Land feature branches into `dev` and verify on the dev channel.
2. When `dev` is stable, merge `dev → staging` and cut a **beta** (`make beta`) for
   TestFlight.
3. Once the beta is validated, merge `staging → main` and cut a **stable** build
   (`make stable`).

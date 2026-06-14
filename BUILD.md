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

## Releasing

1. Land feature branches into `dev` and verify on the dev channel.
2. When `dev` is stable, merge `dev → staging` and cut a **beta** (`make beta`) for
   TestFlight.
3. Once the beta is validated, merge `staging → main` and cut a **stable** build
   (`make stable`).

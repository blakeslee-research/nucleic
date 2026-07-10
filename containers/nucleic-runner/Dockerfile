# Nucleic runner image — the Antimatter runner's host-of-record container
# (docs/ANTIMATTER_RUNNER.md §2, §9).
#
# Layers `nucleicd` (the headless NucleicCore host) onto the sandbox image, so one container is
# simultaneously the host-of-record AND the agent sandbox (`RunSpec.container = nil` — the
# CLOUD_RUNTIME insight): claude/codex/grok, git, gh, and the control-bridge instrumentation all
# come from the base; this image adds only the daemon and its runtime.
#
# ── Linux-build gate ─────────────────────────────────────────────────────────────────────────
# The `nucleicd` Linux binary does NOT exist yet — it is the CLOUD_RUNTIME Phase-2 spike
# (swift-crypto Noise interop, GRDB-on-Linux, NIO approval server, file secret store). Until it
# lands, this image builds only with a prebuilt binary supplied via the build context:
#
#   swift build -c release --product nucleicd   # on a Linux Swift toolchain, when the port lands
#   cp .build/release/nucleicd containers/nucleic-runner/
#   docker build containers/nucleic-runner
#
# The wrangler `containers` block in cloud/nucleic-runner/wrangler.jsonc stays commented until
# this builds; nothing else in the runner stack depends on it (the Worker + pool DO deploy and
# run today, and a self-hosted Mac runs `nucleicd` natively without any container).
FROM ghcr.io/abkslm/nucleic-sandbox:v5

# Swift runtime libraries for the daemon. Static-stdlib builds can skip this layer; keeping it
# explicit documents the dependency either way.
# (When the Linux port lands, prefer: swift build -Xswiftc -static-stdlib.)

COPY nucleicd /usr/local/bin/nucleicd

# The runner's store lives on the container's own (ephemeral) disk; durable state rides git
# remotes + checkpoints per CLOUD_RUNTIME §3.5. Fixed path so checkpoint tooling can find it.
ENV NUCLEIC_RUNNER_DATA_DIR=/var/lib/nucleic-runner
RUN mkdir -p /var/lib/nucleic-runner

# The pool injects the rest of the contract at start (container.ts buildContainerEnv):
#   NUCLEIC_RUNNER_POOL_ID, NUCLEIC_RUNNER_INSTANCE_ID, NUCLEIC_RUNNER_EPOCH,
#   NUCLEIC_RUNNER_INSTANCE_TOKEN, NUCLEIC_RUNNER_CONTROL_URL, NUCLEIC_RELAY_URL (optional).
# nucleicd listens relay-only by default and serves the one-shot pairing payload on the
# loopback control port (9200) for the provisioning proxy (`GET /v1/pool/pairing`).
ENTRYPOINT ["/usr/local/bin/nucleicd"]

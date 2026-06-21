# Nucleic sandbox image — the agent's in-container toolchain.
#
# Built in CI and pushed to GHCR (see .github/workflows/sandbox-image.yml); the macOS app pulls +
# unpacks it at runtime via ContainerEngine (no on-device build, no user-installed tools). Keep the
# tag in sync with `ProjectSandbox.defaultImage` (Sources/NucleicCore/Project.swift) — bump the tag
# whenever this file changes so the app pulls the new image instead of a stale cache.
#
# A Node base with git, the GitHub CLI (`gh`), a cross-language build toolchain, and the Claude Code
# CLI preinstalled. The Swift/Xcode toolchain is deliberately ABSENT — Swift builds run on the host
# via host-exec, not in the sandbox — but agents still get the common build tools (make/gcc from
# build-essential, python3/pip, plus the base image's node/npm) to build and test most repos
# in-container. `gh` is installed from GitHub's official apt repository (authenticated in-sandbox via
# the injected GITHUB_TOKEN) so the agent can open PRs and call the GitHub API.
FROM node:22-bookworm-slim

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        git ca-certificates curl iproute2 \
        build-essential make pkg-config \
        python3 python3-pip python3-venv \
    && mkdir -p -m 755 /etc/apt/keyrings \
    && curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg \
        -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
        > /etc/apt/sources.list.d/github-cli.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends gh \
    && rm -rf /var/lib/apt/lists/*

RUN npm install -g @anthropic-ai/claude-code

WORKDIR /workspace

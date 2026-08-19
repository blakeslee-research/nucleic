#!/usr/bin/env bash
#
# Point this clone at the tracked hooks in githooks/.
#
# Hooks under .git/hooks are neither tracked nor cloned, so a backstop that lives there
# protects exactly one checkout on one machine. core.hooksPath moves them into the tree,
# where they are reviewed, versioned, and shared by every linked worktree — at the cost
# of this one command per clone. Run it after cloning; it is idempotent.

set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

chmod +x githooks/pre-commit

current="$(git config --local --get core.hooksPath || true)"
if [[ "$current" == "githooks" ]]; then
  echo "core.hooksPath already set to githooks/"
else
  if [[ -n "$current" ]]; then
    echo "note: core.hooksPath was '$current'; repointing to githooks/" >&2
  fi
  git config --local core.hooksPath githooks
  echo "core.hooksPath -> githooks/"
fi

echo "installed:"
for hook in githooks/*; do
  [[ -x "$hook" ]] && echo "  $(basename "$hook")"
done

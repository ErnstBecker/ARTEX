#!/usr/bin/env bash
# Regenerate the hashed Playwright lockfile (docs/docker-supply-chain.md).
#
#   scripts/lock-runtime-deps.sh playwright  -> docker/playwright/package-lock.json
#
# Resolution runs inside the pinned node image the Dockerfile uses (digest read from
# the Dockerfile), so the Node version matches the build. Nothing from the
# resolution is installed into the repo except the lockfile itself. Review the diff of
# the lockfile before committing: that diff is the supply-chain change.
set -euo pipefail
cd "$(dirname "$0")/.."

node_image="$(sed -n 's/^FROM .*\(node:[^ ]*@sha256:[0-9a-f]\{64\}\).*/\1/p' Dockerfile | head -1)"
[ -n "$node_image" ] || { echo "could not read the pinned node image from Dockerfile" >&2; exit 1; }

lock_playwright() {
  # --package-lock-only resolves and writes the lockfile without downloading tarballs
  # or running install scripts.
  docker run --rm -v "$PWD/docker/playwright:/w" -w /w -u "$(id -u):$(id -g)" -e HOME=/tmp \
    "$node_image" npm install --package-lock-only --ignore-scripts --no-audit --no-fund
  echo "wrote docker/playwright/package-lock.json"
}

case "${1:-playwright}" in
  playwright) lock_playwright ;;
  *) echo "usage: $0 [playwright]" >&2; exit 2 ;;
esac

#!/bin/sh
# Point apt at snapshot.debian.org at one fixed timestamp (docs/docker-supply-chain.md,
# phase 2). Usage, from a Dockerfile stage:
#
#   ARG DEBIAN_SNAPSHOT
#   RUN --mount=type=bind,source=docker/apt-snapshot.sh,target=/tmp/apt-snapshot.sh \
#       sh /tmp/apt-snapshot.sh "$DEBIAN_SNAPSHOT" && apt-get update && ...
#
# Every apt operation after this resolves against the archive as it was at that
# instant, so two builds with the same timestamp install the same package versions.
# Signature checking stays on: InRelease is verified against the image's
# debian-archive-keyring, and every package against the hashes in it. Only the
# Valid-Until check is disabled, because a snapshot's Release files are past their
# expiry by design. Security fixes arrive only when the timestamp is bumped.
#
# egress-guard/apt-snapshot.sh is a byte-identical copy (its build context is
# egress-guard/); scripts/check-supply-chain.sh fails if they differ.
set -eu
ts="${1:-}"
printf '%s\n' "$ts" | grep -Eq '^[0-9]{8}T[0-9]{6}Z$' || {
  echo "apt-snapshot: expected a timestamp like 20261205T000000Z, got '$ts'" >&2; exit 1; }
. /etc/os-release
c="${VERSION_CODENAME:?no VERSION_CODENAME in /etc/os-release}"
kr=/usr/share/keyrings/debian-archive-keyring.gpg
[ -s "$kr" ] || { echo "apt-snapshot: missing $kr" >&2; exit 1; }
rm -f /etc/apt/sources.list /etc/apt/sources.list.d/*
cat > /etc/apt/sources.list.d/debian-snapshot.sources <<SRC
Types: deb
URIs: http://snapshot.debian.org/archive/debian/$ts
Suites: $c $c-updates
Components: main
Signed-By: $kr
Check-Valid-Until: no

Types: deb
URIs: http://snapshot.debian.org/archive/debian-security/$ts
Suites: $c-security
Components: main
Signed-By: $kr
Check-Valid-Until: no
SRC
cat > /etc/apt/apt.conf.d/99snapshot <<CONF
Acquire::Retries "5";
Acquire::http::Timeout "60";
Acquire::AllowInsecureRepositories "false";
Acquire::AllowDowngradeToInsecureRepositories "false";
APT::Get::AllowUnauthenticated "false";
CONF
echo "apt-snapshot: $c at $ts"

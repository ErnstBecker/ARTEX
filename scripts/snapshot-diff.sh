#!/usr/bin/env bash
# What a DEBIAN_SNAPSHOT bump changes in built images (docs/docker-supply-chain.md,
# section 7, step 5), without building them again.
#
#   scripts/snapshot-diff.sh YYYYMMDDTHHMMSSZ IMAGE...
#
# For each image (built at the current snapshot), points apt at the new instant with
# docker/apt-snapshot.sh, as root in a throwaway container, and simulates
# `apt-get upgrade` (-s: nothing is downloaded or installed). Every final stage runs
# apt-get upgrade from the snapshot, so the simulated upgrades are the package
# versions a rebuild at that instant moves. Prints a markdown list per image.
set -euo pipefail
cd "$(dirname "$0")/.."

[ "$#" -ge 2 ] || { sed -n '5p' "$0" >&2; exit 2; }
ts="$1"; shift
[[ "$ts" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "snapshot-diff: bad timestamp: $ts" >&2; exit 2; }

total=0
for img in "$@"; do
  out="$(docker run --rm --pull never --user 0 --entrypoint sh \
    -v "$PWD/docker/apt-snapshot.sh:/tmp/apt-snapshot.sh:ro" "$img" -c \
    "sh /tmp/apt-snapshot.sh $ts >/dev/null && apt-get update -qq && apt-get -s upgrade")" ||
    { echo "snapshot-diff: apt failed in $img" >&2; exit 1; }
  # Inst libfoo [1.0-1] (1.0-2 Debian-Security:12/oldstable-security [amd64])
  lines="$(printf '%s\n' "$out" | sed -n 's/^Inst \([^ ]*\) \[\([^]]*\)\] (\([^ ]*\) .*/- `\1` \2 -> \3/p')"
  n=0; [ -z "$lines" ] || n="$(printf '%s\n' "$lines" | wc -l)"
  total=$((total + n))
  printf '**`%s`**: %d package(s)\n' "$img" "$n"
  [ "$n" -eq 0 ] || printf '%s\n' "$lines"
  echo
done
echo "snapshot-diff: $total package version(s) move at $ts"

#!/usr/bin/env bash
# Verify a release's images before running them (INSTALL.md, "Prebuilt images").
#
#   scripts/verify-images.sh [-r OWNER/REPO] [-p] artex-images.env
#
# artex-images.env is the release asset listing the five images by digest. This script
# fails (exit 1) unless:
#   - the file has exactly ARTEX_IMAGE, ARTEX_RUNNER_IMAGE, ARTEX_WORKER_IMAGE,
#     ARTEX_EGRESS_PROXY_IMAGE and ARTEX_EGRESS_GUARD_IMAGE, each
#     ghcr.io/<owner, lowercase>/<expected name>@sha256:<64 hex>, nothing else;
#   - `cosign verify` accepts every image: a keyless signature whose certificate was
#     issued to OWNER/REPO's .github/workflows/release.yml running for a v* tag, through
#     GitHub's OIDC issuer, and logged in the public transparency log;
#   - when `gh` is installed: `gh attestation verify` finds the SLSA provenance
#     attestation of every image, made by OWNER/REPO.
# -p then pulls the five images, by digest. -r defaults to the GitHub repository of this
# checkout's `origin` remote. cosign runs from PATH, or else from its official image
# pinned by digest below.
set -euo pipefail

COSIGN_IMAGE="ghcr.io/sigstore/cosign/cosign:v3.1.5@sha256:191099139868a6cd02abae63f2919e0915dcaa7bcc22bda6fbd11fd0dd5599e7"
ISSUER="https://token.actions.githubusercontent.com"

usage() { sed -n '4p' "$0" >&2; exit 2; }
die() { echo "verify-images: $*" >&2; exit 1; }

repo=""
pull=0
while getopts "r:p" opt; do
  case "$opt" in
    r) repo="$OPTARG" ;;
    p) pull=1 ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -eq 1 ] || usage
envfile="$1"
[ -f "$envfile" ] || die "no such file: $envfile"

if [ -z "$repo" ]; then
  url="$(git -C "$(dirname "$0")/.." remote get-url origin 2>/dev/null || true)"
  repo="$(printf '%s' "$url" | sed -E 's#^.*github\.com[:/]+##; s#\.git$##; s#/+$##')"
fi
[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "cannot tell the GitHub repository (got '$repo'); pass -r OWNER/REPO"
owner="${repo%%/*}"
owner_lc="${owner,,}"

declare -A name=(
  [ARTEX_IMAGE]=artex
  [ARTEX_RUNNER_IMAGE]=artex-runner
  [ARTEX_WORKER_IMAGE]=artex-worker
  [ARTEX_EGRESS_PROXY_IMAGE]=artex-egress-proxy
  [ARTEX_EGRESS_GUARD_IMAGE]=artex-egress-guard
)
declare -A ref=()
n=0
while IFS= read -r line || [ -n "$line" ]; do
  n=$((n + 1))
  case "$line" in "" | "#"*) continue ;; esac
  key="${line%%=*}"
  val="${line#*=}"
  [ -n "${name[$key]+x}" ] || die "$envfile:$n: unexpected line: $line"
  [ -z "${ref[$key]+x}" ] || die "$envfile:$n: $key set twice"
  [[ "$val" =~ ^ghcr\.io/${owner_lc}/${name[$key]}@sha256:[0-9a-f]{64}$ ]] ||
    die "$envfile:$n: $key must be ghcr.io/$owner_lc/${name[$key]}@sha256:<digest>, got: $val"
  ref[$key]="$val"
done < "$envfile"
for key in "${!name[@]}"; do
  [ -n "${ref[$key]+x}" ] || die "$envfile: $key is missing"
done

cosign() {
  if type -P cosign >/dev/null; then
    command cosign "$@"
  else
    docker run --rm "$COSIGN_IMAGE" "$@"
  fi
}

# The certificate identity is the workflow file at the tag it ran for. Owner and
# repository names are matched case-insensitively (GitHub treats them so); the rest
# is literal.
repo_re="$(printf '%s' "$repo" | sed 's/[.]/\\./g')"
identity="^https://github\\.com/(?i:${repo_re})/\\.github/workflows/release\\.yml@refs/tags/v[0-9]"
echo "signer: $repo, .github/workflows/release.yml on a v* tag (issuer $ISSUER)"

order=(ARTEX_IMAGE ARTEX_RUNNER_IMAGE ARTEX_WORKER_IMAGE ARTEX_EGRESS_PROXY_IMAGE ARTEX_EGRESS_GUARD_IMAGE)
for key in "${order[@]}"; do
  r="${ref[$key]}"
  cosign verify --certificate-identity-regexp "$identity" --certificate-oidc-issuer "$ISSUER" "$r" > /dev/null ||
    die "signature check failed: $r"
  echo "signature ok   $r"
done

if command -v gh >/dev/null 2>&1; then
  for key in "${order[@]}"; do
    r="${ref[$key]}"
    gh attestation verify "oci://$r" --repo "$repo" --signer-workflow "$repo/.github/workflows/release.yml" > /dev/null ||
      die "provenance check failed: $r"
    echo "provenance ok  $r"
  done
else
  echo "gh not installed: provenance not checked (gh attestation verify oci://<image> --repo $repo)"
fi

if [ "$pull" -eq 1 ]; then
  for key in "${order[@]}"; do docker pull -q "${ref[$key]}"; done
fi
echo "verify-images: OK"

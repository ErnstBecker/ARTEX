#!/usr/bin/env bash
# Refresh the pins Dependabot cannot update (docs/docker-supply-chain.md, section 7).
# .github/workflows/pins.yml runs it weekly and opens a pull request with the result.
#
#   scripts/bump-pins.sh [-s YYYYMMDDTHHMMSSZ] [-r REPORT.md]
#
# Changes the work tree (review it with git diff):
#   - DEBIAN_SNAPSHOT in every Dockerfile: to -s, default today 00:00 UTC, once all
#     three suites are served there; never backwards;
#   - egress-guard's exact package versions, re-resolved at that instant;
#   - the e2e mock LLM's python image: the panel's runtime base (Dockerfile);
#   - SYFT_IMAGE, GRYPE_IMAGE (scan-images.sh), COSIGN_IMAGE (verify-images.sh): the
#     digest of the same tag, re-resolved.
# Reports only (markdown, to stdout and -r):
#   - the BuildKit and binfmt digests pinned in workflows, if their tag moved (a
#     GITHUB_TOKEN may not push changes to workflow files);
#   - newer upstream releases of the builders, the scanners and the worker's tools:
#     bumping those means checking the new release's checksums by hand;
#   - the scan exemptions' review dates.
# Needs docker, curl and python3; gh (or anonymous API calls) for release lookups.
set -euo pipefail
cd "$(dirname "$0")/.."

usage() { sed -n '5p' "$0" >&2; exit 2; }
ts=""; report=""
while getopts "s:r:" opt; do
  case "$opt" in
    s) ts="$OPTARG" ;;
    r) report="$OPTARG" ;;
    *) usage ;;
  esac
done
shift $((OPTIND - 1)); [ "$#" -eq 0 ] || usage
[ -n "$ts" ] || ts="$(date -u +%Y%m%dT000000Z)"
[[ "$ts" =~ ^[0-9]{8}T[0-9]{6}Z$ ]] || { echo "bump-pins: bad timestamp: $ts" >&2; exit 2; }
# snapshot.debian.org answers any later instant with its newest import, so a future
# value would be served now and resolve to something else on every rebuild.
[[ "$ts" > "$(date -u +%Y%m%dT%H%M%SZ)" ]] && { echo "bump-pins: $ts is in the future" >&2; exit 2; }

md="$(mktemp)"; trap 'rm -f "$md"' EXIT
say() { printf '%s\n' "$*" >> "$md"; }
die() { echo "bump-pins: $*" >&2; exit 1; }

dockerfiles=(Dockerfile Dockerfile.runner Dockerfile.worker Dockerfile.egress-proxy egress-guard/Dockerfile)
digest_of() { docker buildx imagetools inspect "$1" | awk '/^Digest:/{print $2; exit}'; }

# ---------------------------------------------------------------- Debian snapshot ---
cur="$(sed -n 's/^ARG DEBIAN_SNAPSHOT=\([0-9TZ]*\).*/\1/p' Dockerfile)"
say "## Debian snapshot"
say ""
if [[ ! "$ts" > "$cur" ]]; then
  say "Unchanged at \`$cur\` (requested \`$ts\` is not later)."
else
  for u in "debian/$ts/dists/bookworm" "debian/$ts/dists/bookworm-updates" \
           "debian-security/$ts/dists/bookworm-security"; do
    code="$(curl -sSL -o /dev/null -w '%{http_code}' --retry 3 "https://snapshot.debian.org/archive/$u/InRelease")"
    [ "$code" = 200 ] || die "snapshot not served: $u/InRelease answered $code"
  done
  sed -i "s/^ARG DEBIAN_SNAPSHOT=.*/ARG DEBIAN_SNAPSHOT=$ts/" "${dockerfiles[@]}"
  say "\`$cur\` -> \`$ts\` (bookworm, bookworm-updates and bookworm-security served)."

  # egress-guard installs exact versions; apt-get fails on one the snapshot lacks.
  eg=egress-guard/Dockerfile
  base="$(sed -n 's/^FROM \(debian:[^ ]*@sha256:[0-9a-f]\{64\}\).*/\1/p' "$eg")"
  [ -n "$base" ] || die "no debian base by digest in $eg"
  mapfile -t pkgs < <(sed -n 's/^ \{6\}\([a-z0-9][a-z0-9.+-]*\)=[^ ]* \\$/\1/p' "$eg")
  [ "${#pkgs[@]}" -gt 0 ] || die "no pinned packages found in $eg"
  resolved="$(docker run --rm -v "$PWD/egress-guard/apt-snapshot.sh:/tmp/s.sh:ro" "$base" sh -c \
    "sh /tmp/s.sh $ts >/dev/null && apt-get update -qq && for p in ${pkgs[*]}; do \
       echo \"\$p \$(apt-cache policy \$p | awk '/Candidate:/{print \$2}')\"; done")"
  say ""
  while read -r p v; do
    { [ -n "$v" ] && [ "$v" != "(none)" ]; } || die "egress-guard: no candidate for $p at $ts"
    old="$(sed -n "s/^ \{6\}$p=\([^ ]*\) \\\\\$/\1/p" "$eg")"
    if [ "$old" != "$v" ]; then
      sed -i "s/^\( \{6\}$p=\)[^ ]*\( \\\\\)\$/\1$v\2/" "$eg"
      say "- egress-guard \`$p\` $old -> $v"
    fi
  done <<< "$resolved"
fi
say ""

# ------------------------------------------------------------------ copies of pins ---
say "## Image pins"
say ""
panel_py="$(sed -n 's/^FROM \(python:[^ ]*@sha256:[0-9a-f]\{64\}\).*/\1/p' Dockerfile | tail -1)"
[ -n "$panel_py" ] || die "no python base by digest in Dockerfile"
e2e=scripts/e2e/override.yml
e2e_py="$(sed -n 's/^ *image: \(python:[^ ]*\).*/\1/p' "$e2e")"
if [ "$e2e_py" != "$panel_py" ]; then
  sed -i "s#^\( *image: \)python:[^ ]*#\1$panel_py#" "$e2e"
  say "- e2e mock LLM image synced to the panel's base: \`$panel_py\`"
fi

# Images pinned in scripts: same tag, current digest.
refresh() { # file VAR
  local file="$1" var="$2" ref repo tag old new
  ref="$(sed -n "s/^$var=\"\([^\"]*\)\"/\1/p" "$file")"
  [[ "$ref" =~ ^([^@]+):([^:@]+)@(sha256:[0-9a-f]{64})$ ]] || die "$file: $var is not tag@digest: $ref"
  repo="${BASH_REMATCH[1]}"; tag="${BASH_REMATCH[2]}"; old="${BASH_REMATCH[3]}"
  new="$(digest_of "$repo:$tag")"
  [[ "$new" =~ ^sha256:[0-9a-f]{64}$ ]] || die "cannot resolve $repo:$tag"
  if [ "$new" != "$old" ]; then
    sed -i "s#^$var=\"$repo:$tag@$old\"#$var=\"$repo:$tag@$new\"#" "$file"
    say "- \`$repo:$tag\` digest moved: ${old:7:12} -> ${new:7:12} ($file)"
  fi
  printf '%s %s\n' "$repo" "$tag"
}
syft="$(refresh scripts/scan-images.sh SYFT_IMAGE)"
grype="$(refresh scripts/scan-images.sh GRYPE_IMAGE)"
cosign="$(refresh scripts/verify-images.sh COSIGN_IMAGE)"

# Images pinned in workflows: report only.
check_workflow_pin() { # regex-for-ref
  local ref repo tag old new
  ref="$(grep -h -o -E "$1" .github/workflows/*.yml | sort -u | head -1)"
  [[ "$ref" =~ ^([^@]+):([^:@]+)@(sha256:[0-9a-f]{64})$ ]] || return 0
  repo="${BASH_REMATCH[1]}"; tag="${BASH_REMATCH[2]}"; old="${BASH_REMATCH[3]}"
  new="$(digest_of "$repo:$tag")"
  if [ "$new" != "$old" ]; then
    say "- **Workflow pin to update by hand:** \`$repo:$tag\` is now \`$new\` (pinned \`${old:0:19}...\`)"
  fi
  printf '%s %s\n' "$repo" "$tag"
}
buildkit="$(check_workflow_pin 'moby/buildkit:[^@ ]+@sha256:[0-9a-f]{64}')"
binfmt="$(check_workflow_pin '(docker\.io/)?tonistiigi/binfmt:[^@ ]+@sha256:[0-9a-f]{64}')"
grep -q '^- ' <<< "$(tail -1 "$md")" || say "No pin copies or digests moved."
say ""

# ---------------------------------------------------------- newer upstream releases ---
latest() { # owner/repo -> tag_name of the latest release
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh api "repos/$1/releases/latest" --jq .tag_name 2>/dev/null || true
  else
    curl -fsSL "https://api.github.com/repos/$1/releases/latest" 2>/dev/null |
      python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("tag_name",""))' 2>/dev/null || true
  fi
}
arg() { sed -n "s/^ARG $2=\([^ ]*\)/\1/p" "$1" | head -1; }
say "## Newer upstream releases (report only)"
say ""
say "| Pin | Where | Pinned | Latest release |"
say "|---|---|---|---|"
newer=0
row() { # name where pinned owner/repo
  local l v; l="$(latest "$4")"; v="${l##*/}"; v="$(sed -E 's/^qemu-//; s/-[0-9]+$//' <<< "$v")"
  [ -n "$v" ] || { say "| $1 | $2 | $3 | (lookup failed) |"; return; }
  if [ "$v" != "$3" ]; then newer=$((newer + 1)); say "| **$1** | $2 | $3 | **$v** |"
  else say "| $1 | $2 | $3 | $v |"; fi
}
row BuildKit workflows "$(cut -d' ' -f2 <<< "$buildkit")" moby/buildkit
row binfmt release.yml "$(cut -d' ' -f2 <<< "$binfmt" | sed 's/^qemu-//')" tonistiigi/binfmt
row syft scan-images.sh "$(cut -d' ' -f2 <<< "$syft")" anchore/syft
row grype scan-images.sh "$(cut -d' ' -f2 <<< "$grype")" anchore/grype
row cosign verify-images.sh "$(cut -d' ' -f2 <<< "$cosign")" sigstore/cosign
w=Dockerfile.worker
row nuclei "$w" "$(arg $w NUCLEI_VERSION)" projectdiscovery/nuclei
row httpx "$w" "$(arg $w HTTPX_VERSION)" projectdiscovery/httpx
row subfinder "$w" "$(arg $w SUBFINDER_VERSION)" projectdiscovery/subfinder
row katana "$w" "$(arg $w KATANA_VERSION)" projectdiscovery/katana
row ffuf "$w" "$(arg $w FFUF_VERSION)" ffuf/ffuf
row dalfox "$w" "$(arg $w DALFOX_VERSION)" hahwul/dalfox
row sqlmap "$w" "$(arg $w SQLMAP_VERSION)" sqlmapproject/sqlmap
row nuclei-templates "$w" "$(arg $w NUCLEI_TEMPLATES_VERSION)" projectdiscovery/nuclei-templates
say ""
say "$newer pin(s) behind. Chromium (\`Dockerfile\`, $(arg Dockerfile CHROMIUM_VERSION)) follows the"
say "Playwright build in \`docker/playwright\`; bump it with Playwright."
say ""

# ------------------------------------------------------------------ scan exemptions ---
say "## Scan exemptions"
say ""
now="$(date -u +%s)"
while read -r img path type reviewed _; do
  case "$img" in "" | "#"*) continue ;; esac
  age=$(( (now - $(date -u -d "$reviewed" +%s)) / 86400 ))
  say "- \`$img\` \`$path\` ($type): reviewed $reviewed, $age days ago"
done < docker/scan-exempt.txt
say ""

cat "$md"
[ -z "$report" ] || cp "$md" "$report"

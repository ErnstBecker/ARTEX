#!/usr/bin/env bash
# Supply-chain policy check for the Dockerfiles (docs/docker-supply-chain.md, principle 8).
#
#   scripts/check-supply-chain.sh                 # every tracked Dockerfile
#   scripts/check-supply-chain.sh path/Dockerfile # just these files (no compose check)
#
# Fails (exit 1) on:
#   from-digest   FROM an image without @sha256:<64 hex> (stage names and scratch are fine)
#   download-hash curl/wget that downloads, in a RUN with no sha256sum check
#   pip-hashes    pip install without --require-hashes
#   npm-ci        npm install / npm i / npm add / yarn add / pnpm add (only npm ci)
#   apt-snapshot  apt-get/apt update|install in a stage that has not run apt-snapshot.sh
#   apk           apk add (Alpine packages cannot be pinned; use the Debian snapshot)
#   snapshot-arg  a Dockerfile using apt-snapshot.sh without one global
#                 ARG DEBIAN_SNAPSHOT=YYYYMMDDTHHMMSSZ
#   snapshot-copy egress-guard/apt-snapshot.sh differs from docker/apt-snapshot.sh
#   apt-upgrade   the final stage, built on a pulled base image, does not run
#                 apt-get upgrade after apt-snapshot.sh: the base image's own packages
#                 would miss the security fixes the pinned snapshot already has
#   snapshot-same the Dockerfiles do not all use the same DEBIAN_SNAPSHOT value
#   dynamic-installer  installers that fetch unpinned code at build time:
#                 bbot --install-all-deps, `playwright install` (download browsers
#                 with pinned sha256s instead), curl/wget piped into a shell
#   compose-image a compose service with an image: we do not build (no build:, or
#                 build: !reset), other than postgres pinned by @sha256 digest or a
#                 release image given as a required variable with no default,
#                 ${ARTEX_..._IMAGE:?...} (docker-compose.ghcr*.yml; the value comes from
#                 a release's artex-images.env, checked by scripts/verify-images.sh)
#   release-cache .github/workflows/release.yml uses a shared cache: a gha cache
#                 (type=gha), any cache-from/cache-to, actions/cache, setup-go without
#                 cache: false, or setup-node with cache: or without
#                 package-manager-cache: false, setup-qemu-action without
#                 cache-image: false, setup-buildx-action without cache-binary: false.
#                 Whatever can write the Actions cache could otherwise put layers,
#                 objects or tools into a release.
#   pin-copies    scripts/e2e/override.yml's python image is not the panel's runtime
#                 base; a golang image tag is not go.mod's go version; a workflow names
#                 a postgres image other than docker-compose.yml's
#   builder-image a workflow's setup-qemu-action without an image: pinned by @sha256, or
#                 setup-buildx-action (docker-container driver) without driver-opts
#                 image=...@sha256 for BuildKit
#
# It is a lexical check over logical instructions (continuation lines joined), so it
# catches the patterns above, not every way of writing them. Review still applies.
set -euo pipefail
cd "$(dirname "$0")/.."

if [ "$#" -gt 0 ]; then
  files=("$@")
else
  mapfile -t files < <(git ls-files | grep -E '(^|/)Dockerfile[^/]*$|\.Dockerfile$')
fi
[ "${#files[@]}" -gt 0 ] || { echo "no Dockerfiles found" >&2; exit 1; }

fail=0
for f in "${files[@]}"; do
  out="$(awk -v FILE="$f" '
    function report(kind, rule, msg) { printf "%s %s:%d [%s] %s\n", kind, FILE, start, rule, msg }
    function short(s) { gsub(/[ \t]+/, " ", s); return length(s) > 110 ? substr(s, 1, 107) "..." : s }
    # Commands in a shell line: split on ; && || | $( ` and drop leading keywords, so a
    # package named curl or wget inside an apt-get install list is not a download.
    function downloads(ins,    n, c, i, w, cmd, piped) {
      sub(/^RUN[ \t]+(--[^ \t]+[ \t]+)*/, "", ins)
      n = split(ins, c, /;|&&|\|\||\$\(|`|\{|\(/)
      dl = 0; piped = 0
      for (i = 1; i <= n; i++) {
        cmd = c[i]; sub(/^[ \t]+/, "", cmd)
        while (cmd ~ /^(then|do|else|if|!|exec|command|env)[ \t]/) sub(/^[a-z!]+[ \t]+/, "", cmd)
        while (cmd ~ /^[A-Za-z_][A-Za-z0-9_]*=[^ \t]*[ \t]/) sub(/^[^ \t]+[ \t]+/, "", cmd)
        if (cmd ~ /^wget([ \t]|$)/ || (cmd ~ /^curl[ \t]/ && cmd ~ /[ \t](-[a-zA-Z]*[oO]|--output|--remote-name)([ \t=]|$)|\|/)) dl = 1
        if (cmd ~ /^(curl|wget)[ \t][^|]*\|[ \t]*(ba|da|z)?sh([ \t]|$)/) piped = 1
      }
      return dl + 2 * piped
    }
    function check(ins,    u, img, n, parts) {
      u = toupper(ins)
      if (u ~ /^FROM[ \t]/) {
        stage++; snap[stage] = 0; upg[stage] = 0; pulled[stage] = 0; fromline[stage] = start
        n = split(ins, parts, /[ \t]+/); img = ""
        for (i = 2; i <= n; i++) if (parts[i] !~ /^--/) { img = parts[i]; break }
        if (img == "" ) return
        if (tolower(img) == "scratch" || (img in stages)) { /* fine */ }
        else {
          pulled[stage] = 1
          if (img !~ /@sha256:[0-9a-f]{64}$/) report("FAIL", "from-digest", "FROM without @sha256 digest: " img)
        }
        for (i = 1; i < n; i++) if (toupper(parts[i]) == "AS") stages[parts[i+1]] = 1
        return
      }
      if (stage == 0 && u ~ /^ARG[ \t]+DEBIAN_SNAPSHOT=/) {
        snapargs++
        if (ins !~ /^ARG[ \t]+DEBIAN_SNAPSHOT=[0-9]{8}T[0-9]{6}Z[ \t]*$/) report("FAIL", "snapshot-arg", "DEBIAN_SNAPSHOT must be YYYYMMDDTHHMMSSZ: " short(ins))
        return
      }
      if (u !~ /^RUN[ \t]/) return
      if (ins ~ /apt-snapshot\.sh/) { snap[stage] = 1; usesnap = 1 }
      if (snap[stage] && ins ~ /apt-get[ \t]+([^;&|]*[ \t])?(upgrade|dist-upgrade)([ \t;]|$)/) upg[stage] = 1
      if (ins ~ /(^|[^a-z-])apt(-get)?[ \t]+([^;&|]*[ \t])?(update|install|upgrade|dist-upgrade)([ \t;]|$)/ && !snap[stage])
        report("FAIL", "apt-snapshot", "apt used before apt-snapshot.sh in this stage: " short(ins))
      if (ins ~ /(^|[^a-z])apk[ \t]+add([ \t]|$)/)
        report("FAIL", "apk", "apk add cannot be pinned; use the Debian snapshot: " short(ins))
      if (ins ~ /pip3?([0-9.]*)?[ \t]+install|-m[ \t]+pip[ \t]+install/ && ins !~ /--require-hashes/)
        report("FAIL", "pip-hashes", "pip install without --require-hashes: " short(ins))
      if (ins ~ /(^|[^a-z])npm[ \t]+(install|i|add|isntall)([ \t;&]|$)|(^|[^a-z])(yarn|pnpm)[ \t]+add([ \t]|$)/)
        report("FAIL", "npm-ci", "only npm ci is allowed: " short(ins))
      d = downloads(ins)
      if (d % 2 == 1 && ins !~ /sha256sum/)
        report("FAIL", "download-hash", "download without a sha256sum check: " short(ins))
      if (d >= 2)
        report("FAIL", "download-hash", "download piped into a shell: " short(ins))
      if (ins ~ /--install-all-deps/)
        report("FAIL", "dynamic-installer", "bbot --install-all-deps installs unpinned dependencies")
      if (ins ~ /playwright(-core)?[^;&|]*[ \t]install[ \t]/ || ins ~ /cli\.js"?[ \t]+install[ \t]/)
        report("FAIL", "dynamic-installer", "playwright install downloads browsers without a pinned hash")
    }
    BEGIN { stage = 0; buf = ""; snapargs = 0; usesnap = 0 }
    {
      line = $0
      if (buf == "") {
        if (line ~ /^[ \t]*(#|$)/) next
        start = NR
      } else if (line ~ /^[ \t]*#/) next
      if (line ~ /\\[ \t]*$/) { sub(/\\[ \t]*$/, " ", line); buf = buf line; next }
      buf = buf line
      sub(/^[ \t]+/, "", buf)
      check(buf); buf = ""
    }
    END {
      if (buf != "") check(buf)
      start = 1
      if (usesnap && snapargs != 1) report("FAIL", "snapshot-arg", "expected exactly one global ARG DEBIAN_SNAPSHOT=..., found " snapargs)
      if (stage > 0 && pulled[stage] && !upg[stage]) {
        start = fromline[stage]
        report("FAIL", "apt-upgrade", "final stage does not run apt-get upgrade after apt-snapshot.sh")
      }
    }
  ' "$f")"
  if [ -n "$out" ]; then
    printf '%s\n' "$out"
    grep -q '^FAIL ' <<<"$out" && fail=1
  fi
  printf 'checked %s\n' "$f"
done

# One snapshot instant for every image, so they all see the same Debian archive.
mapfile -t snaps < <(sed -n 's/^ARG DEBIAN_SNAPSHOT=\([^ ]*\).*/\1/p' "${files[@]}" | sort -u)
if [ "${#snaps[@]}" -gt 1 ]; then
  echo "FAIL [snapshot-same] Dockerfiles use different DEBIAN_SNAPSHOT values: ${snaps[*]}"
  fail=1
elif [ "${#snaps[@]}" -eq 1 ]; then
  echo "checked DEBIAN_SNAPSHOT=${snaps[0]} in every Dockerfile that sets it"
fi

if [ -f docker/apt-snapshot.sh ] && [ -f egress-guard/apt-snapshot.sh ] && [ "$#" -eq 0 ]; then
  if cmp -s docker/apt-snapshot.sh egress-guard/apt-snapshot.sh; then
    echo "checked egress-guard/apt-snapshot.sh is identical to docker/apt-snapshot.sh"
  else
    echo "FAIL egress-guard/apt-snapshot.sh:1 [snapshot-copy] differs from docker/apt-snapshot.sh"
    fail=1
  fi
fi

# Compose: every image a service runs is one we build here (the service has build:,
# and not build: !reset), except postgres, which must be pinned by digest, and the
# release images of the ghcr overlays, which must be required variables without a
# default (a missing artex-images.env stops compose instead of falling back to a tag).
# A service is a two-space-indented key under the top-level services: key.
if [ "$#" -eq 0 ]; then
  mapfile -t composes < <(git ls-files | grep -E '(^|/)(docker-)?compose[^/]*\.ya?ml$')
  for f in "${composes[@]}"; do
    out="$(awk -v FILE="$f" '
      function flush() {
        if (svc != "" && img != "" && !built && img !~ /^postgres:[^@ ]*@sha256:[0-9a-f]{64}$/ && img !~ /^\$\{ARTEX_([A-Z_]+_)?IMAGE:\?[^}]*\}$/)
          printf "FAIL %s:%d [compose-image] service %s pulls an image we do not build: %s\n", FILE, imgline, svc, img
        svc = ""; img = ""; built = 0
      }
      /^[^ \t#]/ { flush(); top = $0; sub(/:.*/, "", top); next }
      top != "services" { next }
      /^  [A-Za-z0-9_.-]+:[ \t]*$/ { flush(); svc = $1; sub(/:$/, "", svc); next }
      svc != "" && /^    build:/ { built = ($0 !~ /!reset/) }
      svc != "" && /^    image:/ {
        img = $0; sub(/^    image:[ \t]*/, "", img); sub(/[ \t]+#.*$/, "", img); gsub(/["\047]/, "", img); imgline = NR
      }
      END { flush() }
    ' "$f")"
    if [ -n "$out" ]; then
      printf '%s\n' "$out"
      fail=1
    fi
    printf 'checked %s\n' "$f"
  done
fi

# Pins that must agree with another pin (full run only). One stale copy means CI tests
# something other than what is built, or a Dependabot bump that cannot build.
if [ "$#" -eq 0 ]; then
  # The e2e mock LLM runs the panel's runtime base (Dockerfile, last FROM python:).
  panel_py="$(sed -n 's/^FROM \(python:[^ ]*@sha256:[0-9a-f]\{64\}\).*/\1/p' Dockerfile | tail -1)"
  e2e_py="$(sed -n 's/^ *image: \(python:[^ ]*\).*/\1/p' scripts/e2e/override.yml)"
  if [ -z "$panel_py" ] || [ "$e2e_py" != "$panel_py" ]; then
    echo "FAIL scripts/e2e/override.yml [pin-copies] llm-mock image '$e2e_py' is not the panel's base '$panel_py' (scripts/bump-pins.sh syncs it)"
    fail=1
  fi
  # golang images on go.mod's go version: the official image sets GOTOOLCHAIN=local.
  gover="$(awk '$1 == "go" {print $2; exit}' go.mod)"
  while IFS=: read -r f n tag; do
    case "$tag" in "golang:$gover" | "golang:$gover-"*) ;;
      *) echo "FAIL $f:$n [pin-copies] $tag is not go.mod's go $gover: bump both together"; fail=1 ;;
    esac
  done < <(grep -n -o -E 'golang:[^@ ]+' "${files[@]}" /dev/null || true)
  # A workflow that names a postgres image must use docker-compose.yml's.
  compose_pg="$(awk '/^  postgres:/ {p = 1; next} p && /^  [^ ]/ {exit} p && /^    image:/ {print $2; exit}' docker-compose.yml)"
  while IFS=: read -r f n ref; do
    [ "$ref" = "$compose_pg" ] || {
      echo "FAIL $f:$n [pin-copies] $ref is not docker-compose.yml's $compose_pg (read it as ci.yml's postgres-image job does)"; fail=1; }
  done < <(git ls-files '.github/workflows/*.yml' | xargs grep -n -o -E 'postgres:[^ "#]*@sha256:[0-9a-f]{64}' /dev/null || true)
  echo "checked pin copies (e2e python = panel base, golang = go $gover, workflow postgres = compose)"
fi

# Workflows. Releases are built from scratch: no cache another workflow could have
# written (release-cache). Every workflow runs its builder images by digest
# (builder-image): setup-qemu's binfmt image runs privileged, and BuildKit builds every
# image we sign. A step is a "- " list item; its keys follow until the next one.
release=.github/workflows/release.yml
workflows=()
if [ -n "${CHECK_RELEASE_WORKFLOW:-}" ]; then
  release="$CHECK_RELEASE_WORKFLOW"; workflows=("$release")
elif [ "$#" -eq 0 ]; then
  mapfile -t workflows < <(git ls-files '.github/workflows/*.yml' '.github/workflows/*.yaml')
fi
for wf in "${workflows[@]}"; do
  [ -f "$wf" ] || continue
  rel=0; [ "$wf" = "$release" ] && rel=1
  out="$(awk -v FILE="$wf" -v REL="$rel" '
    function report(line, rule, msg) { printf "FAIL %s:%d [%s] %s\n", FILE, line, rule, msg }
    function flush() {
      if (REL && uses ~ /^actions\/setup-go@/ && !go_off) report(sline, "release-cache", "setup-go caches GOMODCACHE/GOCACHE unless cache: false")
      if (REL && uses ~ /^actions\/setup-node@/ && (node_cache || !pm_off)) report(sline, "release-cache", "setup-node must have no cache: and package-manager-cache: false")
      if (REL && uses ~ /^docker\/setup-qemu-action@/ && !img_cache_off) report(sline, "release-cache", "setup-qemu-action restores its image from the Actions cache unless cache-image: false")
      if (REL && uses ~ /^docker\/setup-buildx-action@/ && !bin_cache_off) report(sline, "release-cache", "setup-buildx-action restores buildx from the Actions cache unless cache-binary: false")
      if (uses ~ /^docker\/setup-qemu-action@/ && qemu_img !~ /@sha256:[0-9a-f]{64}$/) report(sline, "builder-image", "setup-qemu-action image: must be pinned by @sha256 (default: tonistiigi/binfmt:latest, run privileged)")
      if (uses ~ /^docker\/setup-buildx-action@/ && !docker_driver && bk_img !~ /@sha256:[0-9a-f]{64}$/) report(sline, "builder-image", "setup-buildx-action needs driver-opts: image=moby/buildkit:<version>@sha256:<digest> (default: the moving buildx-stable-1 tag)")
      uses = ""; go_off = 0; node_cache = 0; pm_off = 0; img_cache_off = 0; bin_cache_off = 0; qemu_img = ""; bk_img = ""; docker_driver = 0
    }
    /^[ \t]*#/ { next }
    /^[ \t]*- / { flush(); sline = NR }
    { line = $0; sub(/[ \t]+#.*$/, "", line) }
    line ~ /(^|[ \t-])uses:[ \t]/ { u = line; sub(/.*uses:[ \t]*/, "", u); uses = u
      if (REL && u ~ /^actions\/cache(\/[a-z]+)?@/) report(NR, "release-cache", "actions/cache in a release workflow") }
    REL && line ~ /type=gha/ { report(NR, "release-cache", "gha cache (type=gha)") }
    REL && line ~ /^[ \t]*cache-(from|to):/ { report(NR, "release-cache", "cache-from/cache-to in a release build") }
    line ~ /^[ \t]*cache:[ \t]*false[ \t]*$/ { go_off = 1 }
    line ~ /^[ \t]*cache:[ \t]*[^ \t]/ && line !~ /cache:[ \t]*false/ { node_cache = 1 }
    line ~ /^[ \t]*package-manager-cache:[ \t]*false[ \t]*$/ { pm_off = 1 }
    line ~ /^[ \t]*cache-image:[ \t]*false[ \t]*$/ { img_cache_off = 1 }
    line ~ /^[ \t]*cache-binary:[ \t]*false[ \t]*$/ { bin_cache_off = 1 }
    line ~ /^[ \t]*image:[ \t]/ { v = line; sub(/^[ \t]*image:[ \t]*/, "", v); gsub(/["\047]/, "", v); qemu_img = v }
    line ~ /^[ \t]*driver-opts:/ && line ~ /image=/ { v = line; sub(/.*image=/, "", v); sub(/[ \t,"\047].*$/, "", v); bk_img = v }
    line ~ /^[ \t]*driver:[ \t]*docker[ \t]*$/ { docker_driver = 1 }
    END { flush() }
  ' "$wf")"
  if [ -n "$out" ]; then printf '%s\n' "$out"; fail=1; fi
  if [ "$rel" -eq 1 ]; then printf 'checked %s (release-cache, builder-image)\n' "$wf"; else printf 'checked %s (builder-image)\n' "$wf"; fi
done

if [ "$fail" -ne 0 ]; then
  echo "supply-chain check: FAILED" >&2
  exit 1
fi
echo "supply-chain check: OK"

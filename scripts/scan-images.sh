#!/usr/bin/env bash
# SBOM and vulnerability scan for built images (docs/docker-supply-chain.md, phase 5).
#
#   scripts/scan-images.sh [-o OUTDIR] IMAGE...
#   scripts/scan-images.sh -o /tmp/scan artex:local artex-worker:local
#
# For each image: `docker save` exports it to an archive, syft reads the archive
# (docker-archive:; the scanner never gets the Docker socket) and writes an SPDX SBOM
# (the one we publish) and a syft-JSON SBOM (richer input for grype); grype scans the
# syft-JSON SBOM. Both tools run from their official images pinned by digest, as the
# calling user, with no network for syft. Results in OUTDIR (default: mktemp):
#   sbom/<name>.spdx.json  sbom/<name>.syft.json  grype/<name>.json  summary.md
# where <name> is the image reference with / and : replaced by _.
#
# Report-only by default: exit 0 whatever is found. SCAN_FAIL_ON=<severity>
# (negligible|low|medium|high|critical) makes it exit 1 when any image has a match at
# or above that severity; with SCAN_ONLY_FIXED=1 only matches that have a fixed
# version count. Matches listed in docker/scan-exempt.txt (SCAN_EXEMPT_FILE) never
# fail; they are counted separately. CI uses SCAN_FAIL_ON=high SCAN_ONLY_FIXED=1.
# Every exemption carries the date it was last reviewed; one older than
# SCAN_EXEMPT_MAX_AGE_DAYS (default 60) is a warning in the summary (and a GitHub
# annotation), not a failure. SCAN_TODAY=YYYY-MM-DD overrides today's date (tests).
set -euo pipefail

SYFT_IMAGE="anchore/syft:v1.57.2@sha256:e97e20b6e6d1699c60296b66ab337941724f9bd06ac279d893eda89601fc4b2a"
GRYPE_IMAGE="anchore/grype:v0.122.1@sha256:661583704a253c0448ed63998b5ea2cd9d5a76ee71eedc4aed439b8ce3e93a1c"

out=""
while getopts "o:" opt; do
  case "$opt" in
    o) out="$OPTARG" ;;
    *) sed -n '3,5p' "$0" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -gt 0 ] || { sed -n '3,5p' "$0" >&2; exit 2; }
[ -n "$out" ] || out="$(mktemp -d "${TMPDIR:-/tmp}/artex-scan.XXXXXX")"
mkdir -p "$out/sbom" "$out/grype" "$out/grype-db" "$out/tmp"
out="$(cd "$out" && pwd)"
# The scanner images have no /tmp writable by a non-root user; the image archives and
# syft's unpacked layers go there, so give it disk rather than a tmpfs.
trap 'rm -rf "$out/tmp"' EXIT
fail_on="${SCAN_FAIL_ON:-}"
only_fixed="${SCAN_ONLY_FIXED:-0}"
exempt_file="${SCAN_EXEMPT_FILE:-$(cd "$(dirname "$0")/.." && pwd)/docker/scan-exempt.txt}"
[ -f "$exempt_file" ] || exempt_file=/dev/null
case "$fail_on" in
  ""|negligible|low|medium|high|critical) ;;
  *) echo "SCAN_FAIL_ON must be negligible, low, medium, high or critical: $fail_on" >&2; exit 2 ;;
esac

uid="$(id -u):$(id -g)"

for img in "$@"; do
  name="$(printf '%s' "$img" | tr '/:@' '___')"
  echo "== $img"
  docker image inspect "$img" >/dev/null 2>&1 || { echo "image $img not found; build it first" >&2; exit 1; }
  docker save -o "$out/tmp/$name.tar" "$img"
  docker run --rm --network none --user "$uid" -e HOME=/tmp \
    -v "$out/tmp:/tmp" -v "$out/sbom:/out" "$SYFT_IMAGE" \
    "docker-archive:/tmp/$name.tar" -q -o "spdx-json=/out/$name.spdx.json" -o "syft-json=/out/$name.syft.json"
  rm -f "$out/tmp/$name.tar"
  docker run --rm --user "$uid" -e HOME=/tmp -e GRYPE_DB_CACHE_DIR=/db \
    -v "$out/tmp:/tmp" -v "$out/grype-db:/db" -v "$out/sbom:/sbom:ro" "$GRYPE_IMAGE" \
    "sbom:/sbom/$name.syft.json" -q -o json > "$out/grype/$name.json"
done

python3 -I - "$out" "$fail_on" "$only_fixed" "$exempt_file" "${SCAN_EXEMPT_MAX_AGE_DAYS:-60}" "${SCAN_TODAY:-}" "$@" <<'PY'
import datetime, fnmatch, json, os, sys
out, fail_on, only_fixed, exempt_file, max_age, today, images = (
    sys.argv[1], sys.argv[2], sys.argv[3] == "1", sys.argv[4], int(sys.argv[5]), sys.argv[6], sys.argv[7:])
today = datetime.date.fromisoformat(today) if today else datetime.date.today()
order = ["Critical", "High", "Medium", "Low", "Negligible", "Unknown"]
rank = {s: i for i, s in enumerate(order)}
limit = rank[fail_on.capitalize()] if fail_on else -1
exempt, warnings = [], []
for n, l in enumerate(open(exempt_file), 1):
    if not l.strip() or l.lstrip().startswith("#"):
        continue
    f = l.split()
    try:
        reviewed = datetime.date.fromisoformat(f[3])
        assert len(f) == 4
    except (IndexError, ValueError, AssertionError):
        sys.exit(f"{exempt_file}:{n}: expected IMAGE-GLOB PATH-GLOB ARTIFACT-TYPE REVIEWED(YYYY-MM-DD): {l.strip()}")
    exempt.append(f[:3])
    age = (today - reviewed).days
    if age > max_age:
        warnings.append(f"exemption {f[0]} {f[1]} {f[2]} was last reviewed {f[3]}, {age} days ago "
                        f"(more than {max_age}): review it and update its date ({os.path.basename(exempt_file)}:{n})")
def is_exempt(img, art):
    paths = [l["path"] for l in art.get("locations", [])]
    return any(fnmatch.fnmatch(img, ig) and art["type"] == t and any(fnmatch.fnmatch(p, pg) for p in paths)
               for ig, pg, t in exempt)
rule = (f"{fail_on} or above" + (", with a fix" if only_fixed else "")) if fail_on else "none (report-only)"
lines = [f"Failure threshold: {rule}. Exempt: docker/scan-exempt.txt.", "",
         "| Image | Packages | " + " | ".join(order) + " | with a fix | fails | exempt |",
         "|---|---:|" + "---:|" * (len(order) + 3)]
failing = []
for img in images:
    name = img.replace("/", "_").replace(":", "_").replace("@", "_")
    pkgs = len(json.load(open(f"{out}/sbom/{name}.syft.json"))["artifacts"])
    seen = {}
    for m in json.load(open(f"{out}/grype/{name}.json"))["matches"]:
        # one row per (vulnerability, package, version), as grype's table does
        v, a = m["vulnerability"], m["artifact"]
        fix = v.get("fix", {})
        sev = v.get("severity") or "Unknown"
        seen[(v["id"], a["name"], a["version"])] = dict(
            sev=sev if sev in rank else "Unknown", fixed=fix.get("state") == "fixed",
            fix=",".join(fix.get("versions") or []), exempt=is_exempt(img, a), type=a["type"])
    count = {s: 0 for s in order}
    fixed = bad = ex = 0
    for (vid, pkg, ver), r in sorted(seen.items(), key=lambda kv: rank[kv[1]["sev"]]):
        count[r["sev"]] += 1
        fixed += r["fixed"]
        hit = fail_on and r["sev"] != "Unknown" and rank[r["sev"]] <= limit and (r["fixed"] or not only_fixed)
        if hit and r["exempt"]:
            ex += 1
        elif hit:
            bad += 1
            failing.append(f"{img}: {r['sev']} {vid} {r['type']} {pkg} {ver} (fix: {r['fix'] or 'none'})")
    lines.append(f"| `{img}` | {pkgs} | " + " | ".join(str(count[s]) for s in order) + f" | {fixed} | {bad} | {ex} |")
summary = "\n".join(lines) + "\n"
if warnings:
    summary += "\n> [!WARNING]\n> Stale exemptions:\n" + "".join(f"> - {w}\n" for w in warnings)
    if os.environ.get("GITHUB_ACTIONS"):
        for w in warnings:
            print(f"::warning title=Stale scan exemption::{w}")
if failing:
    summary += "\nFailing matches:\n\n" + "\n".join(f"- {f}" for f in failing) + "\n"
open(f"{out}/summary.md", "w").write(summary)
print(summary)
if os.environ.get("GITHUB_STEP_SUMMARY"):
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a") as f:
        f.write("### Vulnerability scan (syft + grype)\n\n" + summary)
if failing:
    print(f"scan: {len(failing)} matches at or above the threshold", file=sys.stderr)
    sys.exit(1)
PY
echo "results: $out"

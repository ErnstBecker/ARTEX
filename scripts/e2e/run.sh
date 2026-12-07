#!/usr/bin/env bash
# End-to-end tooling check in ARTEX_SANDBOX=required (docs/docker-supply-chain.md, phase 3).
#
#   scripts/e2e/run.sh [-o OUTDIR] [-d COMPOSE_DIR] PANEL_IMAGE WORKER_IMAGE
#   scripts/e2e/run.sh -o /tmp/e2e/after artex:local artex-worker:local
#
# 1. Runs scripts/e2e/probe-image.sh as uid 10001 in both images (`command -v` for the
#    toolbox, Python imports).
# 2. Starts the compose stack from COMPOSE_DIR (default: this checkout) with the panel
#    image swapped in, the runner using WORKER_IMAGE, and a scripted LLM (mock.py; no
#    API key). It creates one targetless task; the mock makes the task's agent run the
#    probe through its Bash tool, so the command goes through the real path: task API,
#    planner, worker agent, sandboxBashTool, runner, egress proxy, worker container.
# 3. Starts the shared browser (POST /api/browser/start) and records the answer.
# 4. Tears everything down: compose project, runner-managed task containers and
#    networks, and the per-run state.
#
# Results land in OUTDIR (default: a new mktemp directory): image-probe-*.txt,
# probe-output.txt (what the agent's Bash returned to the model), browser-start.json,
# task-containers.txt (which image served the task), logs. It needs ports 8787/8788
# free and the images already built (it never builds).
#
# Runner-managed task containers outlive `compose down` and are recovered by label,
# so a leftover from another stack would serve this run's task 1: the script refuses
# to start while any exist. State is kept in OUTDIR/state, never in the checkout's
# ./data or ./keys (the base compose file binds those relative to itself).
set -euo pipefail

E2E_DIR="$(cd "$(dirname "$0")" && pwd)"
compose_dir="$(cd "$E2E_DIR/../.." && pwd)"
out=""
while getopts "o:d:" opt; do
  case "$opt" in
    o) out="$OPTARG" ;;
    d) compose_dir="$(cd "$OPTARG" && pwd)" ;;
    *) sed -n '3,5p' "$0" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))
[ "$#" -eq 2 ] || { sed -n '3,5p' "$0" >&2; exit 2; }
export PANEL_IMAGE="$1" ARTEX_WORKER_IMAGE="$2" E2E_DIR
[ -n "$out" ] || out="$(mktemp -d "${TMPDIR:-/tmp}/artex-e2e.XXXXXX")"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
export E2E_STATE="$out/state" E2E_LOG="$out/log"
mkdir -p "$E2E_STATE/data/tasks" "$E2E_STATE/data/egress-audit" "$E2E_STATE/keys" "$E2E_LOG"
: > "$E2E_LOG/requests.jsonl"
export POSTGRES_PASSWORD=e2e-only-pg ARTEX_RUNNER_TOKEN=e2e-only-runner-token
base=http://127.0.0.1:8787
TOKEN=""

dc() { docker compose -p artex-e2e -f "$compose_dir/docker-compose.yml" -f "$E2E_DIR/override.yml" "$@"; }
api() {
  if [ -n "$TOKEN" ]; then
    curl -sS -m 60 -H "content-type: application/json" -H "Authorization: Bearer $TOKEN" "$@"
  else
    curl -sS -m 60 -H "content-type: application/json" "$@"
  fi
}
json() { python3 -I -c "import json,sys; d=json.load(open(sys.argv[1])); print($2)" "$1"; }

for img in "$PANEL_IMAGE" "$ARTEX_WORKER_IMAGE"; do
  docker image inspect "$img" >/dev/null 2>&1 || { echo "image $img not found; build it first" >&2; exit 1; }
done
left="$(docker ps -aq --filter label=artex.managed_by=artex-runner)"
[ -z "$left" ] || { echo "runner-managed containers already exist (another stack or a leftover): $left" >&2; exit 1; }

echo "== image probe (uid 10001)"
for pair in "panel:$PANEL_IMAGE" "worker:$ARTEX_WORKER_IMAGE"; do
  name="${pair%%:*}" img="${pair#*:}"
  docker run --rm --user 10001:10001 -e HOME=/tmp --entrypoint bash \
    -v "$E2E_DIR/probe-image.sh:/probe.sh:ro" "$img" /probe.sh > "$out/image-probe-$name.txt"
  printf '%s (%s):\n' "$name" "$img"; sed 's/^/  /' "$out/image-probe-$name.txt"
done

teardown() {
  set +e
  echo "== down"
  docker ps -a --filter label=artex.managed_by=artex-runner --format '{{.Names}} {{.Image}}' > "$out/task-containers.txt"
  dc logs artex > "$out/artex.log" 2>&1
  dc logs artex-runner > "$out/runner.log" 2>&1
  dc down -v > "$out/down.log" 2>&1
  docker ps -aq --filter label=artex.managed_by=artex-runner | xargs -r docker rm -f >> "$out/down.log" 2>&1
  docker network ls -q --filter name=artex-task- | xargs -r docker network rm >> "$out/down.log" 2>&1
  # Task files are owned by root and uid 10001; remove them from inside a container.
  docker run --rm --user 0 --entrypoint rm -v "$out:/out" "$ARTEX_WORKER_IMAGE" -rf /out/state
  echo "results: $out"
}
trap teardown EXIT

echo "== up (panel=$PANEL_IMAGE worker=$ARTEX_WORKER_IMAGE)"
dc up -d --no-build postgres artex-runner llm-mock artex > "$out/up.log" 2>&1 || { tail -20 "$out/up.log"; exit 1; }
for _ in $(seq 1 90); do api "$base/api/auth/status" > "$out/auth-status.json" 2>/dev/null && break; sleep 2; done
[ -s "$out/auth-status.json" ] || { echo "panel did not answer" >&2; exit 1; }

setup_token="$(dc logs artex 2>&1 | sed -n 's/.*Setup token for the \/setup page[^:]*: *\([^ ]*\).*/\1/p' | tail -1)"
[ -n "$setup_token" ] || { echo "no setup token in the artex log" >&2; exit 1; }
pw="e2e-$(head -c 12 /dev/urandom | od -An -tx1 | tr -d ' \n')"
api -X POST "$base/api/auth/init" -d "{\"password\":\"$pw\",\"setup_token\":\"$setup_token\"}" > "$out/init.json"
TOKEN="$(json "$out/init.json" 'd.get("token","")')"
[ -n "$TOKEN" ] || { echo "first-run init failed:" >&2; cat "$out/init.json" >&2; exit 1; }

echo "== task"
# The goal needs >= 80 characters and the [targetless] marker for a task without targets.
api -X POST "$base/api/tasks" -d '{"name":"e2e-probe","description":"E2E probe: run the probe command once in Bash and report its output.","goal":"[targetless] Tooling probe: run the e2e probe command once in Bash inside the task sandbox and report its output verbatim. Success means the command output is returned.","seed_first_intent":true,"target_gate":false,"timeout_seconds":300}' > "$out/task-create.json"
tid="$(json "$out/task-create.json" 'd.get("id") or d.get("task",{}).get("id","")')"
[ -n "$tid" ] || { echo "task creation failed:" >&2; cat "$out/task-create.json" >&2; exit 1; }
echo "task id=$tid"
for _ in $(seq 1 120); do grep -q '"kind": "final"' "$E2E_LOG/requests.jsonl" && break; sleep 2; done
sleep 3
python3 -I - "$E2E_LOG/requests.jsonl" > "$out/probe-output.txt" <<'PY'
import json, sys
hits = []
for line in open(sys.argv[1]):
    for c in json.loads(line)["tool_results"]:
        s = c if isinstance(c, str) else json.dumps(c)
        if "E2E-PROBE-DONE" in s:
            hits.append(s)
# The last one: every result in this log comes from this run's fresh state.
print(hits[-1] if hits else "NO PROBE OUTPUT REACHED THE MODEL")
PY
python3 -I -c 'import json,sys,collections; print("mock requests:", dict(collections.Counter(json.loads(l)["kind"] for l in open(sys.argv[1]))))' "$E2E_LOG/requests.jsonl"
api "$base/api/tasks/$tid" > "$out/task.json"
echo "task status: $(json "$out/task.json" 'd.get("task",d).get("status")')"
echo "agent Bash output:"; sed 's/^/  /' "$out/probe-output.txt"

echo "== shared browser"
code="$(api -o "$out/browser-start.json" -w '%{http_code}' -X POST "$base/api/browser/start")"
echo "browser start HTTP $code: $(head -c 200 "$out/browser-start.json")"

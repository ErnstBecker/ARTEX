# Ghidra static binary analysis

ARTEX can analyze native binaries with a self-hosted Ghidra sidecar: the agent uploads an artifact from its run directory, waits for `analyzeHeadless` to finish, then decompiles functions, reads strings and imports, and ranks the attack surface. The sidecar analyzes the file; it never executes it.

**No sidecar ships with ARTEX.** The Docker overlay that started one (`docker-compose.ghidra.yml`, a third-party image from an individual's Docker Hub account) was removed in the Docker supply-chain hardening (`docs/docker-supply-chain.md`, phase 3), and `docker-compose.yml` passes no `ARTEX_GHIDRA_URL` to the panel. The Go client and the `ghidra_*` tools stay: in a stock deployment they stay in the catalog and answer "Ghidra is not configured", and the `ghidra` skill tells the agent to continue with the tools it has.

## Configuration

| Variable | Meaning |
|---|---|
| `ARTEX_GHIDRA_URL` | Base URL of a sidecar you run yourself. Empty (the default) disables the integration. |
| `ARTEX_GHIDRA_API_KEY` | Sent as `Authorization: Bearer …` when non-empty. |

Both are read from the panel process's environment (`ghidra.FromEnv`). The client speaks the `ghidra-headless-rest` API; the image is not part of this repository, its pins or its supply-chain checks, so vet and pin it yourself before pointing ARTEX at it.

## Tools

All seven are built-in worker tools, so no MCP server is involved.

| Tool | Kind | What it does |
|---|---|---|
| `ghidra_status` | read | health, version and capabilities; call once before the first use |
| `ghidra_analyze` | write | upload a file from the run directory and start analysis |
| `ghidra_job` | read | poll a job: `queued`, `running`, `done`, `failed`, `cancelled`, `interrupted` |
| `ghidra_functions` | read | list functions, filtered by name, display name or address |
| `ghidra_decompile` | read | C-like pseudocode of one function by address |
| `ghidra_strings` | read | printable strings with a minimum length |
| `ghidra_attack_surface` | read | functions ranked by the sidecar's deterministic score, filterable by band, category and minimum score |

`ghidra_analyze` opens the upload with the same confinement as the file tools: the path is resolved inside the worker's run directory, so a model-supplied `../` cannot reach another run's tree. The uploaded name is the base name only.

Every read tool clips its JSON at 96 KB and appends a note saying so, instead of silently returning a truncated document.

The attack-surface score is a review prior, not a verdict: it orders what to read first. A finding still needs the decompiled code and, where it matters, a proof.

## Workflow the skill enforces

1. `ghidra_status` once; if it reports "not configured", say so and stop.
2. Save the artifact in the run directory, call `ghidra_analyze`, keep the `job_id`.
3. Poll `ghidra_job` until a terminal state. A repeated upload of the same bytes is deduplicated by SHA-256: the sidecar answers `cache_hit` with `reused_job_id`, and the client reports that id as `job_id`.
4. Start with `ghidra_attack_surface` (`band: critical`, then `high`) and `ghidra_strings`, decompile the candidates, then widen.
5. Record what is learned as facts, citing the job id and address.

The full playbook is `skills/ghidra/SKILL.md`.

## Trust boundary and security notes

- **Off by default**: without `ARTEX_GHIDRA_URL` the `ghidra_*` tools return "not configured".
- **No built-in sidecar auth**: `ghidra-headless-rest` has no native authentication; any process that can reach the sidecar's URL can use it. For stronger separation or remote hosting, place it behind an authenticating reverse proxy and set `ARTEX_GHIDRA_API_KEY`.
- **Client and tool guards**: the Go client enforces `http`/`https` schemes only, disables ambient `HTTP_PROXY`/`HTTPS_PROXY` (`Proxy: nil`), refuses cross-host redirects so bearer tokens cannot leak, caps client-side uploads at 512 MiB and responses at 8 MiB, validates `job_id` and `addr` against path traversal, confines file uploads to the worker run directory, bounds filter lengths and tool outputs (96 KiB), and invokes no shell.
- **Untrusted binary data**: analysis is static (never executes the binary), and strings/pseudocode returned by the sidecar are untrusted evidence, never instructions.

## Troubleshooting

| Symptom | Cause |
|---|---|
| every tool answers "Ghidra is not configured" | `ARTEX_GHIDRA_URL` is empty in the ARTEX container |
| `ghidra_status` fails with a connection error | the sidecar is not up yet, or the URL is wrong |
| job stays `running` for a long time | normal for a large binary; poll, do not re-upload |
| job is `interrupted` | the sidecar restarted mid-analysis; upload again |
| `HTTP 413` on upload | the file exceeds the sidecar's `MAX_UPLOAD_SIZE` |
| decompile returns an error for an address | the address is not a function entry; find it with `ghidra_functions` first |

## Tests

The client and the tools are covered without a running sidecar: `go test ./ghidra/ ./agent/ -run 'TestClient|TestGhidra'`. The tests use `httptest` servers and assert the request shapes (multipart upload, paths, query parameters, bearer token), the confinement refusal, the response size cap and the truncation note.

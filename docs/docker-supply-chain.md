# Docker supply chain analysis

Goal: know where every byte that goes into the images we run comes from, and use
that as the basis for rewriting the Dockerfiles with verifiable provenance.

Survey of `main` at `7d0605d9`, 2026-12-06. Phases 1 and 2 (section 5) applied on branch
`hardening/docker-phase-1`, 2026-12-06; tables below reflect that state.

## 1. Images

| Image | Dockerfile | Bases | Role | Secrets? |
|---|---|---|---|---|
| `artex:local` (panel) | `Dockerfile` | `node:22-bookworm-slim`, `golang:1.26.11-bookworm`, `debian:bookworm-slim`, `python:3.12-slim-bookworm` | UI, API, orchestration, shared browser (Chromium only since phase 3; no toolbox) | **Yes**: LLM keys, Postgres password, JWT, `secret.key` |
| `artex-runner:local` | `Dockerfile.runner` | `golang`, `debian:bookworm-slim` | Creates containers through `docker.sock` | Runner token + **root on the host** |
| `artex-worker:local` | `Dockerfile.worker` | `golang`, `debian:bookworm-slim` | Runs the agent's commands; holds the recon toolbox (phase 3) | No |
| `artex-egress-proxy:local` | `Dockerfile.egress-proxy` | `golang`, `debian:bookworm-slim` | The worker's only way out | No |
| `artex-egress-guard:local` (optional) | `egress-guard/Dockerfile` | `debian:bookworm-slim` (was `alpine:3.20`, end-of-life) | Host firewall | `NET_ADMIN` + host network |
| `postgres:16-alpine` | none (pulled, by digest) | — | Database | Data of every task |
| ~~`biniamfd/ghidra-headless-rest:1.2.1` (optional)~~ | removed in phase 3 (overlay deleted) | — | — | — |
| ~~`ghcr.io/baarai/artex*` (optional)~~ | removed in phase 3 (`docker-compose.ghcr.yml` deleted; phase 5 recreates it for our own signed images by digest) | — | — | — |

Every Docker Hub base image is pinned by **sha256 digest**.
~~`docker-compose.bench.yml` references `Dockerfile.bench`, which does not exist in the repo.~~
Removed in phase 1.

## 2. Every external source

Verification legend: **strong** = hash pinned in the repo; **medium** = signed
by the package repository (authentic, but the version can change); **weak** =
TLS only, the version can change and nothing is checked.

### Build time

| # | Where | What | Origin | How it is pinned | Verification |
|---|---|---|---|---|---|
| 1 | all | Base images | Docker Hub (official) | sha256 digest | strong |
| 2 | `Dockerfile:22` | Frontend deps | registry.npmjs.org | `package-lock.json` (747 `integrity` entries), `npm ci --ignore-scripts` | strong |
| 3 | `Dockerfile:34`, runner, worker, proxy | Go modules | proxy.golang.org | `go.sum` + sum.golang.org | strong |
| 4 | `Dockerfile.worker`, tools stage (was `Dockerfile`; same pins, phase 3) | nuclei, httpx, subfinder, katana, ffuf, dalfox | GitHub Releases | version + per-arch sha256 | strong |
| 5 | `Dockerfile.worker`, tools stage | sqlmap | GitHub (git clone) | tag + asserted commit | strong |
| 6 | `Dockerfile.worker`, nuclei templates stage | nuclei-templates | GitHub (git clone) | tag + asserted commit | strong |
| 7 | ~~`Dockerfile`, `node-fetch` stage~~ removed with Node in phase 3; `docker/node/` keys kept for the next phase | Node 22.23.4 | nodejs.org | per-arch sha256 **and** OpenPGP signature of `SHASUMS256.txt.asc` by a release key pinned in `docker/node/` (phase 2) | strong |
| 8 | ~~`Dockerfile` bbot block~~ removed in phase 3 | bbot and its dependencies | PyPI | `requirements-bbot.lock` with `--require-hashes` | strong |
| 9 | every Debian stage that runs apt | `apt` packages | snapshot.debian.org at `DEBIAN_SNAPSHOT` | archive frozen at one instant, set once per Dockerfile; Debian GPG signature (phase 2; was deb.debian.org, no version) | strong |
| 10 | `egress-guard/Dockerfile` | dnsmasq-base, iptables, ipset, bash, tini, iproute2 | snapshot.debian.org | snapshot **and** exact package versions; Debian GPG signature (phase 2; was Alpine, no version) | strong |
| 11 | `Dockerfile.worker` apt list (phase 3; was a hashed pip lock in `Dockerfile`) | python3-requests, -bs4, -lxml, -yaml, -jinja2, -colorama, -tqdm | snapshot.debian.org | Debian snapshot (row 9); `requirements-runtime.{in,lock}` and the pip step are gone | strong |
| 12 | ~~`Dockerfile` (Playwright block)~~ not installed in any image since phase 3; `docker/playwright/` kept for the next phase | `@playwright/mcp`, `@playwright/cli`, `playwright` | registry.npmjs.org | `docker/playwright/package-lock.json` (7 packages, `integrity` on each), `npm ci --ignore-scripts`; build asserts installed versions = Dockerfile ARGs | strong (phase 1; was weak) |
| 13 | `Dockerfile`, `chromium-fetch` stage | Chromium 159.0.8154.6 (one build, was 2) + its system deps | Playwright CDN + apt snapshot | per-arch sha256 ARGs; deps from the snapshot (phase 3) | strong |
| 14 | ~~`Dockerfile` bbot block~~ removed in phase 3 | `bbot -y --install-all-deps` | many (apt, pip, GitHub, git) through the bbot modules' Ansible tasks | **nothing pinned in the repo**; the Dockerfile comment itself says module extras are resolved at build time | **unknown** |
| 15 | ~~`Dockerfile` (bbot block)~~ removed in phase 3 | chromium (arm64 only) | apt, snapshot | snapshot (phase 2) | strong |

### Runtime / install

| # | Where | What | Origin | Verification |
|---|---|---|---|---|
| 16 | ~~`docker-compose.ghcr.yml`~~ removed in phase 3 | Prebuilt images | `ghcr.io/baarai` | tag (not digest); a Sigstore attestation exists but the compose file does not check it |
| 17 | ~~`docker-compose.ghidra.yml`~~ removed in phase 3 | Ghidra REST | `biniamfd/…` (an individual's Docker Hub account) | digest pinned, contents not audited |
| 18 | `install.sh:142` | Docker Engine | `curl get.docker.com \| sh` | weak |
| 19 | `install.sh:315` | Postgres | `postgres:16-alpine` | digest, same as `docker-compose.yml` (phase 1; was tag only) |

## 3. Risks, by priority

1. ~~**`bbot --install-all-deps` (#14).**~~ Fixed in phase 3: bbot is out of every image (it returns in the next phase with selected modules and hashed deps). The biggest black box: it downloads
   binaries and packages during the build with nothing pinned here, and the
   result lands in the image that holds the secrets. Observed in the phase 1
   builds: it installs dependencies for **142 modules** (Ansible collections,
   django, flask, numpy, neo4j, pymongo, apt packages, ...), and it **overrides
   versions pinned by bbot's own hashed lock** inside `/opt/bbot`, e.g.
   pycryptodome 3.24.1 -> 3.23.0 and pyyaml 6.0.3 -> 6.0.4. The hashed
   `requirements-bbot.lock` therefore does not describe what ends up installed.
2. ~~**Playwright `npm install -g` (#12).**~~ Fixed in phase 1 (lockfile + `npm ci`).
   Residual: every stable `@playwright/mcp` (0.0.73-0.0.86) and `@playwright/cli`
   (0.1.12-0.1.25) release depends on an exact **alpha** `playwright`/`playwright-core`
   (currently `1.66.0-alpha-2026-11-18`); no stable combination exists, so the alpha
   stays, now pinned by integrity hash.
3. ~~**Playwright's Chromium (#13).**~~ Fixed in phase 3: one Chromium build, pinned by sha256 per architecture. Residual: Google publishes no linux-arm64 build, so the arm64 zip has a single source (the Playwright CDN); the amd64 zip is byte-identical on Google's bucket.
4. ~~**`pip install` without hashes (#11).**~~ Fixed in phase 1.
5. ~~**Offensive toolbox in the panel image.**~~ Fixed in phase 3 (moved to the worker). hashcat, hydra, impacket, bbot,
   chromium and so on greatly widen the attack surface of the only image that
   holds secrets. The worker, where commands actually run under
   `ARTEX_SANDBOX=required`, has only the basics.
6. ~~**Unversioned apt/apk (#9, #10, #15).**~~ Fixed in phase 2 (Debian snapshot).
   Residuals: security fixes now arrive only when `DEBIAN_SNAPSHOT` is bumped
   (section 7), and packages preinstalled in a base image are not upgraded by the
   snapshot at all; they change only with the base image digest.
7. **Digests chosen upstream (#1, #4, #7).** The mechanism is strong, but the
   values came from the upstream author. They need one independent re-check.
8. ~~**Third-party prebuilt images (#16, #17).**~~ Fixed in phase 3: both compose files that pulled them are gone, and the `compose-image` rule keeps it that way. Docker installs are always a local build until phase 5 publishes our own signed images.

## 4. Rewrite principles

1. **Nothing enters without a hash pinned in the repo.** Images by digest, files
   by sha256, pip with `--require-hashes`, npm with a lockfile and `npm ci`, apt
   from `snapshot.debian.org` at a fixed date.
2. **No dynamic installers.** No `--install-all-deps`, `playwright install` or
   `curl | sh`. Every download appears explicitly in a Dockerfile.
3. **Fetch and build in separate stages.** A networked `fetch` stage does every
   verified download; later stages run with `RUN --network=none` wherever possible.
4. **Lean panel.** Offensive tools leave the panel and live only in the worker.
5. **We build everything.** No pulls from `ghcr.io/baarai` or `biniamfd/*`.
6. **Evidence of what was built.** SBOM (syft), scan (grype or trivy) and
   signature (cosign) for our images in the fork's CI.
7. **Controlled updates.** Renovate/Dependabot opens PRs for digests and
   versions; nothing updates on its own.
8. **Automated check.** A CI script that fails on any `FROM` without a digest,
   download without a sha256, `pip install` without `--require-hashes`, or npm
   install other than `npm ci`.

## 5. Phased plan

| Phase | Scope | Risk of breakage |
|---|---|---|
| 1 ✅ | Re-check existing digests and sha256s; hashed lock for the runtime pip install; dedicated lockfile for Playwright (`npm ci` in its own directory); digest in `install.sh`; remove `docker-compose.bench.yml` | low |
| 2 ✅ | apt/apk from a fixed-date snapshot; Node signature check; check script in CI | low |
| 3+4 ✅ | Merged. Toolbox moved from the panel to the worker (same pins); bbot and Playwright out of every image; Chromium only in the panel, pinned by sha256; dynamic installers are check failures; Ghidra overlay removed; compose `image:` rule; end-to-end task test before and after | high |
| 4b (next) | Bring back, **in the worker**: Playwright (`docker/playwright/` lockfile with `npm ci`, Node from the signed `node-fetch` stage, the pinned Chromium instead of `playwright install`) and bbot (selected modules only, every module dependency hashed, no `--install-all-deps`) | medium |
| 5 (in progress) | Fork CI: build, SBOM, scan, signing, publishing to the fork's registry; recreate `docker-compose.ghcr.yml` pointing at those images by digest (and teach the `compose-image` rule to accept them) | low |
| 6 | Move every image from Debian 12 bookworm to Debian 13 trixie (see below) | medium |

### Future task: Debian 13 trixie (phase 6, after phase 5)

Every image we build is on Debian 12 bookworm: `debian:bookworm-slim`,
`golang:1.26.11-bookworm`, `node:22-bookworm-slim` and `python:3.12-slim-bookworm`
as bases, and `bookworm`/`bookworm-security` as the snapshot suites. Bookworm is now
in LTS, so its support window is shorter and narrower than trixie's. (The pulled
`postgres:16-alpine` is Alpine-based and is not part of this move.)

Do it as its own phase, after phase 5, so that the CI from phase 5 (build, SBOM,
scan) shows the package diff and the vulnerability delta of the move:
- switch the four base images to their trixie tags, by digest;
- `docker/apt-snapshot.sh` already reads the codename from `/etc/os-release`, so
  the suites follow the base image; re-resolve the snapshot instant (section 7);
- re-pin egress-guard's exact package versions for trixie;
- trixie's apt verifies signatures with `sqv` instead of `gpgv`: re-run the
  empty-keyring negative test from phase 2;
- re-check the toolbox packages (hashcat, hydra, ncrack, python3-impacket, ...)
  exist under the same names, and rebuild the hashed locks if the Python or Node
  versions of the bases change.

### Phase 1 results (2026-12-06)

- [x] **Independent re-check, no divergence found.**
  - Base images (#1): all 7 pinned digests (node, golang, debian, python, alpine,
    postgres, and `biniamfd/ghidra-headless-rest`) exist in their Docker Hub
    repository, their content hashes to the pinned digest, and each tag still
    points to that digest. Config of each official image matches the tag
    (NODE 22.23.5, Go 1.26.11, Python 3.12.16, PG 16.16).
  - Release binaries (#4): 12 assets (nuclei, httpx, subfinder, katana, ffuf,
    dalfox x amd64/arm64) downloaded and hashed locally; all match the Dockerfile
    and the publisher's checksums file (katana/dalfox also match GitHub's
    upload-time asset digest).
  - Node 22.23.4 tarballs (#7): match the Dockerfile and nodejs.org `SHASUMS256.txt`
    (signature checked in phase 2, below).
  - sqlmap 1.9.9 (#5) and nuclei-templates v10.5.1 (#6): tag commits match.
  - `requirements-bbot.lock` (#8): every hash of the 68 packages belongs to the
    declared version on PyPI.
- [x] **Runtime pip lock (#11):** `requirements-runtime.in` -> `requirements-runtime.lock`,
  generated by `scripts/lock-runtime-deps.sh pip` inside the pinned python image;
  Dockerfile installs with `--require-hashes --only-binary=:all:` (no sdist builds).
- [x] **Playwright lock (#12):** `docker/playwright/package.json` + `package-lock.json`
  (`scripts/lock-runtime-deps.sh playwright`), `npm ci --ignore-scripts` into
  `/opt/playwright`, binaries linked into `/usr/local/bin`. Verified: Chromium
  159.0.8154.6 launches as uid 10001 through the `playwright-core` MCP loads;
  `server/playwright_pins_test.go` passes unchanged.
- [x] **`install.sh` postgres by digest (#19).**
- [x] **`docker-compose.bench.yml` removed.**

Build note: on the build host, a stale BuildKit cache entry made the frontend
`npm ci` step (`web` stage) hang with no output; one `--no-cache` build of the
`web` target cleared it. Unrelated to the Dockerfile changes.

### Phase 2 results (2026-12-06)

- [x] **apt from snapshot.debian.org (#9, #15).** `docker/apt-snapshot.sh` rewrites the
  sources of a stage to `snapshot.debian.org/archive/{debian,debian-security}/<ts>`
  (suites `bookworm`, `bookworm-updates`, `bookworm-security`), `Signed-By` the
  image's `debian-archive-keyring`, `Check-Valid-Until: no`, and sets
  `AllowInsecureRepositories`/`AllowUnauthenticated` to false. Each Dockerfile has
  one global `ARG DEBIAN_SNAPSHOT=20261205T000000Z`; every stage that runs apt
  (`Dockerfile` tools, node-fetch and runtime; the runner, worker and egress-proxy
  final stages; egress-guard) calls the script through a bind mount, so it is not
  left in the image. The runtime stage keeps the snapshot sources, so the apt calls
  made by `bbot --install-all-deps` and `playwright install --with-deps` use them too:
  all 333 apt downloads of the panel build went to snapshot.debian.org.
  Verified: with an empty keyring apt refuses the repository (`is not signed`).
- [x] **egress-guard on Debian (#10).** Alpine 3.20 is end-of-life and Alpine's CDN
  keeps only the newest build per branch, so the image moved to
  `debian:bookworm-slim@sha256` + the snapshot, with exact versions
  (`dnsmasq-base=2.90-4~deb12u2`, `iptables=1.8.9-2`, `ipset=7.17-1`,
  `bash=5.2.15-2+b13`, `tini=0.19.0-1+b3`, `iproute2=6.1.0-3`). tini moved to
  `/usr/bin/tini`. `selftest.sh` (10/10, real ipset/iptables/dnsmasq in the
  container's own namespace) and `test_entrypoint_shim.sh` pass. Image: 94 MB.
  `egress-guard/apt-snapshot.sh` is a byte-identical copy of `docker/apt-snapshot.sh`
  (its build context is `egress-guard/`); the check script enforces that.
- [x] **Node signature (#7).** New `node-fetch` stage: imports `docker/node/release-keys.asc`,
  fails unless the keyring holds exactly the fingerprints in
  `docker/node/release-keys.list` (the 8 current releasers only: nodejs/release-keys
  `gpg-only-active-keys` at `481637f8`, identical to the "Primary GPG keys" in
  nodejs/node's README at main `609ac804`; the 21 keys of past releasers, which
  `keys.list` also carries, are not accepted), verifies
  the clearsigned `SHASUMS256.txt.asc`, requires exactly one `VALIDSIG` by a pinned
  primary key (v22.23.4: `5BE8A3F6C8A5C01D106C0AD820B1A390B168D356`), and requires
  the tarball hash to equal both the pinned digest and the hash in the signed text.
  gnupg stays in that stage; only the unpacked tree reaches the runtime image.
  Negative tests: wrong pinned digest fails; signer key removed fails.
- [x] **`scripts/check-supply-chain.sh`**, run by the new `supply-chain` job in
  `.github/workflows/ci.yml` (with shellcheck of the new scripts). Fails on FROM
  without `@sha256`, curl/wget downloads in a RUN without `sha256sum`, download piped
  into a shell, `pip install` without `--require-hashes`, `npm install`/`yarn add`/
  `pnpm add`, apt before `apt-snapshot.sh` in a stage, `apk add`, a missing or
  malformed `DEBIAN_SNAPSHOT`, different snapshot values across Dockerfiles, and a
  drifted `egress-guard/apt-snapshot.sh`. Warns (phase 3) on `--install-all-deps`
  and `playwright install`. Against upstream `main` it reports 9 failures (6 apt, 1
  pip, 1 npm, 1 apk); on this branch it passes with the 2 phase-3 warnings.

Residuals found in phase 2, not yet handled:
- ~~`.github/workflows/ci.yml` runs its test Postgres service as `postgres:16-alpine`
  by tag.~~ Fixed: both CI service containers (`go`, `go-stable` jobs) use the
  `docker-compose.yml` digest.
- `README.md` documents a backup command with an unpinned `alpine` image (run by
  the operator, not built).
- snapshot.debian.org becomes a build dependency: if it is down or throttles, the
  build fails (it does not fall back to deb.debian.org). apt retries 5 times.

### Phase 3 (merged phases 3 + 4): baseline, before any change (2026-12-06)

Finding that triggered the merge: with `ARTEX_SANDBOX=required` (the default) the
agent's Bash always runs in the worker (`agent/sandbox.go` `sandboxBashTool`, no local
fallback), custom command/script tools also run there (`server/customtool.go`), and
every stdio MCP, `playwright-mcp` included, is skipped on the panel
(`server/assembly.go`). The panel's toolbox is therefore unreachable by agents.

Panel-process use of the panel image (from the code): Go starts only `artex-exec-wrap`
(worker), `bash` (isolation probe), a Python interpreter for custom scripts (local only
in `ARTEX_SANDBOX=off`; in required mode `customtool.go` still requires one to be
detectable on the panel before dispatching to the worker) and Chromium for the opt-in
shared browser (`ARTEX_SHARED_BROWSER`, off in every compose file). Nothing in Go reads
`/opt/wordlists`, sqlmap, nuclei-templates or bbot (`ingest_bbot` only parses JSONL).

Baseline = commit `28a71688` built as `artex:baseline` and `artex-worker:baseline`.

**Before**, `command -v` as uid 10001 in each image, and the same probe run by the agent's
Bash in a real required-mode task (scripted LLM, see below):

| Tool | panel image | worker image | agent Bash in a task (required) |
|---|---|---|---|
| nuclei, httpx, subfinder, katana, ffuf, dalfox, sqlmap | present | missing | **missing** |
| bbot | present | missing | **missing** |
| hydra, hashcat | present | missing | **missing** |
| nmap | present | present | present |
| node, playwright-cli, playwright-mcp | present | missing | **missing** |
| `import requests, bs4, lxml, yaml, jinja2` | OK | fails (`No module named 'requests'`) | **fails** |
| shared browser `POST /api/browser/start` | HTTP 200, running | — | — |

The task's Bash ran as `10001:10001` in a worker container, as expected.

How the task was run: compose stack from the baseline worktree with a scripted
OpenAI-compatible LLM (no external key): its "model" answers the goal decomposer with
one `set_goals` call and any agent that offers `Bash` with one Bash call running the
probe; everything after the model (task API, planner, worker agent, `sandboxBashTool`,
runner, egress proxy, worker) is the real code path. The same script runs the "after"
check.

### Phase 3 results (2026-12-06)

**Panel (`Dockerfile`).** Removed: the tools and nuclei-templates stages, sqlmap,
wordlists, the offensive apt list, the pip step (`requirements-runtime.in`/`.lock`
deleted), Node (`node-fetch` stage), the bbot block and the Playwright block. Kept:
the `python:3.12-slim-bookworm` base (`server/customtool.go` requires a Python
interpreter on the panel before it dispatches a custom script to the worker), the
executor user, the setuid strip, skills. Added: a `chromium-fetch` stage that downloads
Chromium 159.0.8154.6 (the build Playwright revision 1255 installed before) from
`cdn.playwright.dev/builds/cft/…` and fails unless the zip matches a pinned sha256 per
architecture:

| Arch | Zip | sha256 | Sources checked |
|---|---|---|---|
| amd64 | `linux64/chrome-linux64.zip` | `370601106c1b5619aae5f06f7a3fdc60836486135934779461e2a208d777f596` | Playwright CDN and Google's `chrome-for-testing-public`: identical |
| arm64 | `linux-arm64/chrome-linux-arm64.zip` | `4a9ea5f9422e268fff9df19908365b6d1e92da154607d0f90c7138cf6c42ce38` | Playwright CDN only (Google publishes no linux-arm64) |

The unpacked amd64 `chrome` is byte-identical to the baseline image's
`/root/.cache/ms-playwright/chromium-1255/chrome-linux64/chrome`. Its system libraries
and fonts are the list `playwright install --with-deps chromium` installs on debian12
(playwright-core `nativeDeps`, unchanged), now from the snapshot. `ENV
ARTEX_BROWSER_EXECUTABLE=/opt/chromium/chrome`, which `findChromium`
(`server/sharedbrowser.go`) reads first, so no Go change. The build fails if `ldd`
finds a missing library or a headless `--dump-dom about:blank` fails.
`server/playwright_pins_test.go` now reads the pins from `docker/playwright/package.json`
(the Dockerfile has no `PLAYWRIGHT_*` ARGs any more).

**Worker (`Dockerfile.worker`).** Gained the tools stage and the nuclei-templates stage
moved verbatim (all 22 version/sha256/commit ARGs diffed identical against `28a71688`),
`/opt/sqlmap`, `/opt/nuclei-templates` with `NUCLEI_TEMPLATES_DIR` and
`DISABLE_NUCLEI_TEMPLATES_PUBLIC_DOWNLOAD`, and from the snapshot: the panel's former
apt list (hashcat, hydra, john, ncrack, ssh-audit, sshpass, arp-scan, arping, fping,
netdiscover, nfs-common, rpcbind, ripgrep, wget, vim, whois, …), python3-impacket,
-paramiko, -scapy, the seven libraries that replace the pip lock, and
python-is-python3 (sqlmap runs through `#!/usr/bin/env python`). Still uid 10001 by
default, 0 setuid/setgid files. The Python libraries are now Debian bookworm's
versions on the worker's Python 3.11.2: requests 2.28.1, beautifulsoup4 4.11.2, lxml
4.9.2, PyYAML 6.0, Jinja2 3.1.2, colorama 0.4.6, tqdm 4.64.1 (the pip lock had requests
2.32.3, lxml 5.3.0, …; older, but security-patched by Debian and pinned by the snapshot).

**Image sizes:** panel 5.22 GB → 976 MB; worker 290 MB → 1.6 GB.

**bbot when absent.** `skills/bbot-recon/SKILL.md` gained gate 0: `command -v bbot`;
if missing, stop, do not install it, say so in one sentence and use
subfinder/httpx/katana/ffuf/nuclei. `ingest_bbot` on a missing file now says that bbot
is not in the stock worker image (test `TestIngestBbotMissingFileExplainsAbsence`).

**Ghidra.** `docker-compose.ghidra.yml` and its README/`.env.example` sections are
removed; `docs/ghidra.md` now describes an operator-run sidecar only.
`ghidra/compose_test.go` checks that the overlay stays gone and `docker-compose.yml`
wires no `ARTEX_GHIDRA_URL`; `TestGhidraTools_ReportNotConfigured` still passes.

**`check-supply-chain.sh`.** `--install-all-deps` and `playwright install` are now
FAIL (`dynamic-installer`), no WARN level remains. New `compose-image` rule: a compose
service with `image:` and no `build:` fails unless it is postgres pinned by
`@sha256`. Negative tests: the `28a71688` Dockerfile fails twice (bbot, playwright);
the removed Ghidra overlay and an unpinned `postgres:16-alpine` fail; a quoted,
commented, digest-pinned postgres passes. It first failed only on
`docker-compose.ghcr.yml` (4 services, `ghcr.io/baarai/*` by tag); that file was then
removed (decision below), and the check passes with zero failures and zero warnings.
The rule covers deployment compose files (`docker-compose*.yml`, `compose*.yml`), not
the e2e overlay `scripts/e2e/override.yml`, whose only pulled image (the mock LLM's
Python) is pinned by the panel's own digest. shellcheck `-S warning` clean.

**GHCR compose removed.** `docker-compose.ghcr.yml` is deleted; README, INSTALL.md,
docs/SANDBOX.md, `.env.example` (`ARTEX_IMAGE_TAG`), the Desktop/sandbox overlays and
the installation issue template now say that Docker installs are always a local build
(the standalone `docker run` example builds `artex:local` too). Phase 5 recreates it
pointing at our own signed images by digest. `.github/workflows/release.yml` still
publishes upstream-named images; it is phase 5's to rewrite.

**playwright-cli when absent.** `skills/playwright-cli/SKILL.md` got the same gate as
bbot: `command -v playwright-cli` first; if missing, stop, do not install it (no npm,
npx or `playwright install`), say so in one sentence and continue with installed tools.
It was already unreachable from the agent's Bash before this phase (before table).

**After**, same probe, same task script, images `artex:local` / `artex-worker:local`:

| Tool | panel image | worker image | agent Bash in a task (required) |
|---|---|---|---|
| nuclei, httpx, subfinder, katana, ffuf, dalfox, sqlmap | missing | present | **present** |
| bbot | missing | missing | missing (dropped, see below) |
| hydra, hashcat | missing | present | **present** |
| nmap | missing | present | present |
| node, playwright-cli, playwright-mcp | missing | missing | missing (dropped, see below) |
| `import requests, bs4, lxml, yaml, jinja2` | fails | OK | **OK** |
| shared browser `POST /api/browser/start` | HTTP 200, running | — | — |

Versions printed by the agent's Bash in the task: `Nuclei Engine Version: v3.11.1`,
httpx `Current Version: v1.12.0`, `ffuf version: 2.3.0`, sqlmap `1.9.9#stable`; it ran
as `10001:10001` in a fresh `artex-worker:local` container.

Drops, each unavailable to agents in required mode before the change (before table):

| Dropped | Where it was | Why it is safe in required mode | Comes back |
|---|---|---|---|
| bbot (`/opt/bbot`, `--install-all-deps`) | panel | agent Bash runs in the worker, which never had it | phase 4b, worker |
| Node, `playwright`, `playwright-cli`, `playwright-mcp`, Playwright's second Chromium | panel | stdio MCPs (the seeded browser MCP included) are skipped in required mode; agent Bash never saw them | phase 4b, worker |
| everything listed above, in **`ARTEX_SANDBOX=off`** | panel | **not safe: off mode runs agent commands on the panel, which now has only its base tools** (no toolbox, no Python libraries, no browser MCP). Approved explicitly by the owner on 2026-12-06 | the worker, once off mode is retired or pointed at it |

**E2E script: `scripts/e2e/run.sh`** (kept for phase 4b), with `mock.py` (scripted
LLM), `override.yml` and `probe-image.sh`:

```bash
scripts/e2e/run.sh -o /tmp/e2e/after artex:local artex-worker:local
# against another checkout (e.g. a git worktree of a baseline commit):
scripts/e2e/run.sh -d /path/to/worktree -o /tmp/e2e/before artex:baseline artex-worker:baseline
```

It probes both images as uid 10001, runs the task, starts the shared browser and
tears down in an EXIT trap; shellcheck runs on it in the `supply-chain` CI job. It
never builds. Lessons built in: task containers the runner starts outlive `compose
down` and are recovered by label (the first "after" attempt reused the baseline run's
leftover `artex-worker:baseline` container for task 1, so its output was discarded),
so the script refuses to start while runner-managed containers exist and removes them
and their `artex-task-*` networks at teardown; and the base compose file binds
`./data` and `./keys` relative to itself, so the script keeps all state in
`OUTDIR/state` instead. The results above were reproduced with the in-repo script.

### Phase 5: our own CI (in progress)

Goal: every image we run is built, scanned and signed by our own workflows.

**Step 0, integration (2026-12-06).** The fork `ErnstBecker/ARTEX` is `origin`;
`upstream` is BaaRai/ARTEX, fetch only (push URL `DISABLED`). `hardening/docker-phase-1`
was merged into `main` with a merge commit. The DeepSeek issue/PR triage bot was
disabled on the fork before anything ran, then removed (`.github/workflows/bot.yml`,
`.github/scripts/bot.sh`, `scripts/test-bot-context.sh` and their CI/verify lines).
First CI run on the fork: run 47725605202 on `967f20cf`, all 8 jobs green. Workflows
only ran on the fork once they were enabled on its Actions page; the push alone did
not trigger them. Upstream `main` is 41 commits ahead of the fork point; integrating
those is a separate decision.

**Step 1, CI builds and tests the images.** New `images` job in `ci.yml`, on every
push to main, pull request and manual run:
- builds all five images with `docker/bake-action` from `docker-compose.yml` +
  `docker-compose.egress.yml`, so CI builds exactly what `docker compose build` does
  (`artex`, `artex-runner`, `artex-worker`, `artex-egress-proxy`, `egress-guard`), with
  one GitHub Actions cache scope per image (`mode=max`);
- runs `scripts/check-supply-chain.sh`, then `scripts/e2e/run.sh` against the loaded
  `artex:local` / `artex-worker:local`, and uploads the results as `e2e-results`.

`scripts/e2e/run.sh` now passes or fails on its own instead of only recording: the
probe output must reach the model and show every tool in `E2E_EXPECT_TOOLS` (default:
nuclei, httpx, subfinder, katana, ffuf, dalfox, sqlmap, hydra, hashcat, nmap; phase
4b adds bbot and Playwright), the Python libraries, uid 10001 and a nuclei engine
version; a container of this task must have run the worker image; the shared browser
must answer HTTP 200. Two safety fixes found while testing next to a running ARTEX
stack: the runner adopts *every* `artex.managed_by=artex-runner` container on the
daemon (there is no per-stack label), so the script now refuses to start while
8787/8788 are in use, and its teardown removes only this run's task containers
(`artex.task=<task id>`) and network (`artex-task-<task id>`), never another stack's.
Locally the bake built all five images and the checker passed; the e2e ran in CI
only, because the owner's stack held the ports.

First CI run: PR #1 on the fork, run 47735084240 on `fa374c44`, all 9 jobs green. The
`images` job took 8.5 min: bake 5 min 52 s with a cold cache, checker OK, e2e 30 s with
all 16 checks `ok` (Nuclei Engine v3.11.1, httpx v1.12.0, ffuf 2.3.0, sqlmap
1.9.9#stable, uid 10001, task container `artex-worker:local`, browser HTTP 200),
results uploaded as artifact `e2e-results`. `docker image ls` on the runner reports
larger sizes than locally (panel 1.33 GB, worker 2.27 GB, runner 145 MB, egress-proxy
136 MB, egress-guard 141 MB); the step 2 SBOMs give comparable numbers.

**Step 2, SBOM and vulnerability scan (report-only).** `scripts/scan-images.sh` runs
syft (`anchore/syft:v1.57.2`) and grype (`anchore/grype:v0.122.1`), both from their
official images pinned by digest, the same rule as our `FROM` lines, rather than
actions that download binaries with an install script. Each image is exported with
`docker save` and syft reads the archive (`docker-archive:`), with `--network none`:
no scanner container gets the Docker socket (the first version mounted it; changed
at the owner's request, same package and match counts). Per image: an SPDX SBOM (the
one to publish), a syft-JSON SBOM that grype scans, grype JSON, and a severity table
(also written to the CI job summary). The `images` job runs it after the e2e and
uploads `sbom-and-scan` (30 days). The disk-cleanup step was dropped: the runner had
87 GB free before it ran. It started report-only; the findings below were shown to the
owner before choosing a threshold.

Findings on 2026-12-06, report-only (local images from this branch, grype DB of that day; one row
per vulnerability and package):

| Image | Packages | Critical | High | Medium | Low | Negligible | Unknown | with a fix |
|---|---:|---:|---:|---:|---:|---:|---:|---:|
| `artex` (panel) | 289 | 5 | 120 | 240 | 34 | 183 | 26 | 31 |
| `artex-worker` | 1243 | 149 | 1063 | 1286 | 150 | 1055 | 34 | 184 |
| `artex-runner` | 110 | 18 | 111 | 139 | 19 | 109 | 26 | 11 |
| `artex-egress-proxy` | 95 | 2 | 50 | 102 | 19 | 70 | 2 | 11 |
| `artex-egress-guard` | 117 | 2 | 76 | 139 | 19 | 98 | 25 | 11 |

What they are:
- **Debian packages, no fix (most of every row).** Bookworm packages that Debian
  marks `not-fixed` or `wont-fix` (no DSA: minor, disputed, or left for the next
  release). No version we can pin removes them; the trixie move (phase 6) is what
  reduces them. Example: the runner's 18 Critical are curl/libcurl4 (16) and libc (2),
  all `wont-fix`.
- **Debian packages, fixed in our own snapshot (all five images).** `zlib1g`
  (CVE-2026-85091 High, CVE-2026-27171), `libpam*` (CVE-2025-6020 High,
  CVE-2024-22365) and `libzstd1`: the fixed versions (`deb12u1`/`deb12u3`, from
  `bookworm-security`) are in snapshot `20261205T000000Z`, but the images keep the
  base image's older copies because nothing upgrades them. 6 packages upgradable.
- **Worker: prebuilt Go tools (114 Critical/High with a fix).** The release binaries of
  nuclei, httpx, subfinder, katana, ffuf and dalfox were built by their projects with
  Go 1.26.0, 1.26.5 and 1.27.1, and embed `golang.org/x/net` (down to v0.7.0),
  `pgx` v5.7.2, `brotli`, `klauspost/compress`, `kin-openapi`, `go-jose`, `grpc`,
  `x/crypto` versions with fixes available. Only new upstream releases, or building
  the tools from source with our Go, change that.
- **Panel: Python and pip from the `python:3.12-slim-bookworm` base.** CPython 3.12.16
  (fixes only in later minor versions) and pip 25.0.1 (6 advisories); the panel never
  runs pip.
- **Our own Go binaries (`artex`, runner, egress-proxy): no Go findings** (Go 1.26.11,
  current modules); govulncheck agrees.
- **Not seen by the scan:** the pinned Chromium in the panel (an unpacked zip that
  syft does not identify as a package) and the nuclei templates (data). Their versions
  are tracked by the Dockerfile pins instead.

**Decided (owner, 2026-12-06): fail on Critical/High that have a fix, in every image,
except the Go modules inside the worker's prebuilt third-party tools**, and fix the
Debian packages our snapshot already has, in the same step:
- every final stage now runs `apt-get upgrade` from the pinned snapshot right after
  `apt-get update`; still reproducible, since the snapshot is a fixed instant. New
  checker rule `apt-upgrade`: the final stage of a Dockerfile built on a pulled base
  must run it after `apt-snapshot.sh` (the old `Dockerfile.runner` fails it at its
  final `FROM`);
- `scripts/scan-images.sh` takes `SCAN_FAIL_ON=<severity>` and `SCAN_ONLY_FIXED=1`
  (CI: `high`, `1`) and reads exemptions from `docker/scan-exempt.txt` (image glob,
  path glob, artifact type, each with a reason and a way out). Exempt matches are
  still counted, in their own column; failing matches are listed in the summary;
- `docker/scan-exempt.txt` lists `go-module` matches in `/usr/local/bin/{nuclei,httpx,
  subfinder,katana,ffuf,dalfox}` of the worker. Way out: bump those pins when
  upstream releases with current modules exist, or build them from source.
  Every line carries the date it was last reviewed (these: 2026-12-06); one older
  than 60 days (`SCAN_EXEMPT_MAX_AGE_DAYS`) adds a warning block to the job summary
  and a GitHub annotation, without failing. A line without a valid date stops the
  scan. Tested with `SCAN_TODAY=2027-02-15`: six warnings, exit 0.

After, same day and grype DB, with the threshold on:

| Image | Critical | High | Medium | with a fix | fails | exempt |
|---|---:|---:|---:|---:|---:|---:|
| `artex` (panel) | 5 | 115 | 235 | 20 | 0 | 0 |
| `artex-worker` | 149 | 1058 | 1281 | 173 | 0 | 114 |
| `artex-runner` | 18 | 106 | 134 | **0** (was 11) | 0 | 0 |
| `artex-egress-proxy` | 2 | 45 | 97 | **0** (was 11) | 0 | 0 |
| `artex-egress-guard` | 2 | 71 | 134 | **0** (was 11) | 0 | 0 |

The panel's 20 remaining fixable findings are Medium (CPython 3.12.16 and pip 25.0.1
from the base image); the worker's 59 non-exempt fixable ones are Medium too.
Negative test: the worker scanned with `SCAN_EXEMPT_FILE=/dev/null` exits 1 and lists
all 114 matches (e.g. `High GO-2026-6610 go-module golang.org/x/net v0.59.0 (fix:
0.60.0)`). The rebuilt images pass the e2e in CI only (the owner's stack held the ports).

CI with the threshold on: PR #1, run 47741199799 on `f6d3d152`. The `images` job took
7 min (bake 3 min 31 s on a warm cache, checker OK with `apt-upgrade`, e2e 31 s with
all 16 checks `ok` on the upgraded images, scan 2 min 18 s with 0 failing matches);
its scan table is identical to the local one above.

**Step 3, `release.yml`: our images, our signatures.** Rewritten so that everything a
release ships is built by this workflow from the tagged commit:
- **Images.** All five, linux/amd64 and linux/arm64, under
  `ghcr.io/<github.repository_owner, lowercased>/` (the fork: `ghcr.io/ernstbecker/`):
  `artex` (panel), `artex-runner`, `artex-worker`, `artex-egress-proxy`,
  `artex-egress-guard`. Order per image, on a `v*` tag:
  1. build both platforms and push **by digest only** (no tag);
  2. pull both platform manifests and run `scripts/scan-images.sh` with the CI
     threshold: the release gate, which also writes the SPDX SBOMs;
  3. `cosign sign --recursive` (keyless: a Fulcio certificate for this workflow's
     GitHub OIDC identity, logged in Rekor), index and platform manifests;
  4. `cosign attest --type spdxjson` of each platform's SBOM;
  5. `actions/attest-build-provenance` (SLSA provenance, Sigstore-signed) for the
     index, pushed to the registry;
  6. `cosign verify` / `cosign verify-attestation` with the exact identity users are
     told to require, then the version tag (and `latest`, unless the tag is a
     pre-release such as `v1.2.3-rc.1`), then the anonymous-pull check.
  An image that fails the scan stays an untagged, unsigned digest that nothing points
  to. BuildKit's own (unsigned) SBOM/provenance are off, so the index holds only the
  two platform images. cosign comes from `sigstore/cosign-installer` at v3.1.5, the
  version whose sha256s are pinned inside the action.
- **Release assets.** The zips, `SHA256SUMS`, the CycloneDX SBOM of the binary, and
  new `artex-images.env`: the five signed references by digest
  (`ARTEX_IMAGE=ghcr.io/ernstbecker/artex@sha256:...`, ...), listed in `SHA256SUMS`,
  covered by the provenance attestation with the zips, and quoted in the release
  body. Step 4's install path reads it. Pre-release tags make a GitHub pre-release.
- **Removed:** publishing to Docker Hub (opt-in through repository variables, unsigned,
  not our registry) and the upstream `ghcr.io/baarai/*` names.
- **Changed:** the binaries build with the exact Go version from `go.mod` (1.26.11)
  instead of the newest 1.26.x.
- **No shared cache in a release.** Anything that can write the Actions cache (any
  workflow run on `main`) could otherwise put layers or compiled objects into a
  release, which would reuse them instead of fetching and verifying everything again.
  The publishing build has `no-cache: true` (the first draft of this step still had
  `cache-from`/`cache-to type=gha`, caught in review before any release ran);
  setup-go has `cache: false` (its default caches GOMODCACHE and GOCACHE, so a
  poisoned build cache would reach the binaries) and setup-node
  `package-manager-cache: false` with no `cache:`. Checker rule `release-cache` fails
  on any `type=gha`, `cache-from`/`cache-to`, `actions/cache`, setup-go without
  `cache: false`, or setup-node with a cache, in `.github/workflows/release.yml`
  (`CHECK_RELEASE_WORKFLOW=<file>` checks another file); the previous release.yml
  fails it six times. CI keeps its caches: it publishes nothing.
- **Builder images by digest, and no cache restores by the docker actions.** The cache-free
  dry run (47801736374) still read the Actions cache: `docker/setup-qemu-action` restored
  `tonistiigi/binfmt:latest` from it (`cache-image` defaults to true), an image run
  `--privileged` and chosen by tag. Every build, CI and release, also ran BuildKit from
  the moving tag `moby/buildkit:buildx-stable-1`. Now setup-qemu uses
  `tonistiigi/binfmt:qemu-v10.2.3@sha256:400a4873...` for arm64 only, with
  `cache-image: false`, and setup-buildx (release and CI) uses
  `driver-opts: image=moby/buildkit:v0.35.1@sha256:baf6138e...` with
  `cache-binary: false`; both are the digests that ran in that dry run. Checker:
  `release-cache` also requires those two flags in `release.yml`, and a new rule
  `builder-image` requires, in every workflow, setup-qemu's `image:` and setup-buildx's
  BuildKit image pinned by `@sha256`. The previous `release.yml` fails four times, the
  previous `ci.yml` once.
- A manual run (`workflow_dispatch`) is a dry run: it builds the binaries and both
  image platforms and pushes, signs and releases nothing.

Checked locally: actionlint clean (the remaining notes are pre-existing ones in
`ci.yml`); the gate's path from a platform manifest pulled by digest (an arm64 one too)
through `docker save` and `scan-images.sh` works, and SBOM file names match what the
signing step reads. Not yet run on GitHub. First release on the fork: GHCR creates
new packages **private**, so the anonymous-pull check fails until each of the five
packages is set to Public (once), then the failed jobs are re-run.

Second dry run (run 47801736374 on `b0c009b7`, no cache): green in 10 min. All five
binaries, all five images for both platforms (the panel's arm64 build skipped the
render as designed) and the release job. PR #1's CI on the same commit: green, 9 jobs,
e2e 16/16, scan 0 failing.

First dry run (run 47791776021 on `7de011d0`, `workflow_dispatch` from the branch, no
cache): `frontend` and four images (runner, worker, egress-proxy, egress-guard) built
for both platforms. Two failures, both fixed:
- `binaries (darwin, amd64)`: the version names the zips and the SBOM, and the branch
  name `ci/phase-5-images` made them paths (`zip` exit 12; the matrix then cancelled the
  rest). Upstream only ever dispatched from `main`. Now `ARTEX_RELEASE_VERSION` is the
  tag on a release and `dryrun-<sha>` on a manual run.
- the panel's **linux/arm64** build: Chromium's smoke test aborted under QEMU (its GPU
  and renderer child processes die with `SIGTRAP`, `ptrace: Function not implemented`,
  then "GPU process isn't usable. Goodbye."). This was the first arm64 build of the
  phase 3 panel. The `ldd` check (every shared library resolves) still runs for every
  platform; the headless render runs on native builds only (`TARGETARCH` =
  `BUILDARCH`) and an emulated build prints that it skipped it. Gap: Chromium has not
  yet run on real arm64 hardware. GitHub's native arm64 runners for public
  repositories would close it (and speed up the arm64 builds); not done in this phase.

**FreeRDP and the snapshot bump.** The next CI run (47791676284) failed its scan gate on
156 matches, all `libfreerdp2-2`/`libwinpr2-2` in the worker (hydra's RDP support):
Debian published `2.11.7+dfsg1-6~deb12u2` to `bookworm-security` at 2026-12-06 02:43 UTC,
after our instant, and grype's database learned of it overnight. The threshold did what
it is for. Fix (owner's decision): `DEBIAN_SNAPSHOT` 20261205T000000Z ->
**20261207T000000Z**, following section 7 (served: all three suites 200;
egress-guard's six pins unchanged at the new instant). What moved (`dpkg-query -W`,
old-snapshot images rebuilt from cache vs new): **two packages, both in the worker**,
`libfreerdp2-2` and `libwinpr2-2` `deb12u1` -> `deb12u2`; panel, runner, egress-proxy and
egress-guard unchanged. Checker OK; egress-guard `selftest.sh` pass=10 fail=0; scan with
the threshold: 0 failing in every image, worker Critical 149 -> 103 and High
1058 -> 948. The native amd64 panel build still runs the headless render.

**Update check and release link point at the fork.** `server/update_check.go` asked
`BaaRai/ARTEX`'s latest release and the web UI linked to its Releases page, so users of
this fork were sent to binaries our workflow did not build. Both now use
`ErnstBecker/ARTEX` (opt-in check unchanged: `ARTEX_UPDATE_CHECK=1`).

**Step 4, prebuilt images by digest.** The ghcr install path is back, for our images only:
- `docker-compose.ghcr.yml`: `artex`, `artex-runner` and the build-only `artex-worker`
  and `artex-egress-proxy` get `build: !reset null` and
  `image: ${ARTEX_..._IMAGE:?...}`, required variables with no default.
  `docker-compose.ghcr-egress.yml` does the same for `egress-guard` (separate, because
  that service exists only with the egress overlay). Values come from the release's
  `artex-images.env`; without it compose stops ("required variable ARTEX_IMAGE is
  missing") instead of falling back to a tag or a local build. The runner never pulls,
  so `--profile build-only pull` fetches the worker and proxy; the runner gets their
  digests through the same `ARTEX_WORKER_IMAGE`/`ARTEX_EGRESS_PROXY_IMAGE`.
- `scripts/verify-images.sh [-r OWNER/REPO] [-p] artex-images.env` fails closed unless
  the file has exactly the five keys, each `ghcr.io/<owner>/<expected name>@sha256:<64
  hex>`, and `cosign verify` accepts each image for
  `^https://github\.com/(?i:OWNER/REPO)/\.github/workflows/release\.yml@refs/tags/v[0-9]`
  and issuer `https://token.actions.githubusercontent.com`; with `gh`, it also requires
  the provenance attestation (`--signer-workflow` the same file). OWNER/REPO defaults to
  the checkout's `origin`. Without cosign on PATH it runs cosign's official image
  (v3.1.5, pinned by digest). Tested: another namespace, a tag instead of a digest, a
  missing key and an extra line are rejected before any network call; well-formed but
  unsigned references fail at `cosign verify` (through the container fallback, after a
  bug where `command -v` found the script's own `cosign` function was fixed with
  `type -P`). Positive verification needs the first real release.
- Checker: `compose-image` now treats `build: !reset` as no build, and accepts a pulled
  image only as postgres by digest or `${ARTEX_..._IMAGE:?...}`. Tested in a scratch
  repository: both ghcr overlays pass; a tag, a literal digest, a variable with a
  default and a variable of another name all fail.
- `docker compose ... config` with a sample `artex-images.env`: all five services use
  the digests, none has a build section, the runner's `ARTEX_WORKER_IMAGE` is the worker
  digest.
- README and INSTALL.md: new INSTALL section "Prebuilt images (ghcr, signed)" (verify,
  pull by digest, `up`; the manual `cosign verify` and `gh attestation verify` commands;
  egress and update notes). Option 3 "prebuilt binaries" points at this fork's Releases
  and `gh attestation verify <zip> --repo ErnstBecker/ARTEX --signer-workflow
  .../release.yml`; clone URLs and the release/CI/Go badges point at the fork (the
  license badge is unchanged); `docs/SANDBOX.md` and `.env.example` no longer say Docker
  installs are always a local build.

**Step 5, keeping the pins fresh (proposal approved 2026-12-07, 7-day cooldown).**
Two mechanisms, split by what each can update; nothing merges by itself.

| Pin | Where | Updated by |
|---|---|---|
| base images by digest (node, golang, debian, python) | 5 Dockerfiles | Dependabot `docker` |
| postgres by digest | `docker-compose.yml` | Dependabot `docker-compose` |
| action SHAs | workflows | Dependabot `github-actions` |
| npm lockfiles | `web/`, `docker/playwright/`, `skills/api-recon/scripts/` | Dependabot `npm` |
| Go modules | `go.mod` | Dependabot `gomod` |
| `DEBIAN_SNAPSHOT`, egress-guard's apt versions | 5 Dockerfiles | `pins.yml` |
| e2e mock's copy of the panel base | `scripts/e2e/override.yml` | `pins.yml` |
| syft, grype, cosign images (same tag, digest) | `scan-images.sh`, `verify-images.sh` | `pins.yml` |
| BuildKit, binfmt images | workflows | by hand; `pins.yml` reports a moved digest |
| worker tools, templates, sqlmap; scanner/builder versions | `Dockerfile.worker`, scripts | by hand; `pins.yml` reports newer releases |
| Chromium | `Dockerfile` | by hand, with Playwright |

- **Dependabot** (`.github/dependabot.yml`, extended from upstream's docker + actions
  entries): weekly, one grouped pull request per ecosystem and directory,
  `cooldown: default-days: 7` everywhere (a release is proposed only after a week in
  public). Upstream's ignores stay (node major; python minor/major; golang
  minor/major), plus postgres major. `egress-guard/` added to the docker directories.
  golang gets its own group: a golang patch release also needs `go.mod`'s go line,
  and its pull request fails `pin-copies` until both match. Chosen over Renovate: built
  in, no third-party app with write access, no stored token.
- **ci.yml reads postgres from `docker-compose.yml`.** The Go test jobs had a copy of
  the digest; a Dependabot compose bump would have left it stale, and `pins.yml`
  cannot edit workflow files (a `GITHUB_TOKEN` push may not touch
  `.github/workflows/`). New job `postgres-image` (sparse checkout of
  `docker-compose.yml`, fails unless the reference is `postgres:...@sha256:<64 hex>`);
  `go` and `go-stable` use `${{ needs.postgres-image.outputs.image }}` as their service
  image. Deviation from the proposal, which had `pins.yml` sync that copy.
- **`scripts/bump-pins.sh [-s TS] [-r REPORT]`**: moves `DEBIAN_SNAPSHOT` to `-s`
  (default today 00:00 UTC) once bookworm, bookworm-updates and bookworm-security answer
  200 there, never backwards and never into the future (snapshot.debian.org answers a
  future instant with its newest import, which would change on every rebuild);
  re-resolves egress-guard's exact versions in its pinned base; syncs the e2e mock's
  python image to the panel's; re-resolves the digest of the syft, grype and cosign tags.
  Reports, as markdown: BuildKit/binfmt digest drift, newer upstream releases of
  BuildKit, binfmt, syft, grype, cosign, nuclei, httpx, subfinder, katana, ffuf, dalfox,
  sqlmap and nuclei-templates, and each scan exemption's age. Tested: no-op today; a
  later instant today moves all five Dockerfiles; a stale egress-guard version
  (`dnsmasq-base ...deb12u1`) and a wrong e2e digest are both repaired; a malformed and
  a future instant are refused. First report: cosign v3.1.6, httpx v1.13.1, katana
  v1.9.0, dalfox v3.3.0, sqlmap 1.10 and nuclei-templates v10.5.4 are newer than the
  pins.
- **`scripts/snapshot-diff.sh TS IMAGE...`**: what a bump moves, without building twice.
  In each image (built at the current snapshot), as root in a throwaway container, it
  points apt at `TS` and simulates `apt-get upgrade` (`-s`). Every final stage runs
  `apt-get upgrade`, so that list is what a rebuild moves. Checked against the real
  bump above: images built at `20261205T000000Z`, simulated to `20261207T000000Z`, give
  exactly the two worker packages (`libfreerdp2-2`, `libwinpr2-2` deb12u1 -> deb12u2)
  and 0 elsewhere, the same as the `dpkg-query` diff of the two builds.
- **`.github/workflows/pins.yml`**, Mondays 04:23 UTC and manual (`open_pr: false` for a
  report only). Job `bump` (`contents: read`): runs `bump-pins.sh`; if the snapshot
  moved, builds HEAD's five images (no cache) in a worktree and adds
  `snapshot-diff.sh`'s list to the report; runs the checker; uploads the patch and the
  report; writes both to the job summary. Job `pull-request` (`contents: write`,
  `pull-requests: write`, `actions: write`; only on `main`): refuses a patch touching
  `.github/workflows/`, commits it as `github-actions[bot]`, force-pushes
  `pins/update`, opens or updates its pull request with the report as body, then
  `gh workflow run ci.yml --ref pins/update` (a `GITHUB_TOKEN` push starts no
  workflow; the dispatched run's checks attach to the same commit).
- **Checker `pin-copies`** (full run): `scripts/e2e/override.yml`'s python image equals
  the panel's runtime base; every `golang:` tag is `go.mod`'s go version; a workflow
  naming a postgres image names `docker-compose.yml`'s. Tested: each of the three
  fails on a deliberate mismatch.
- **`builder-image` covers `pins.yml`** (it sets up buildx with the pinned BuildKit and
  `cache-binary: false`).

## 6. Open decisions

- ~~**Ghidra:**~~ **Decided (phase 3): overlay removed.** The Go client and `ghidra_*` tools stay and answer "not configured"; an operator-run sidecar still works through `ARTEX_GHIDRA_URL`.
- ~~**bbot:**~~ **Decided (phase 3): out of the images now, back in the worker in phase 4b** with selected modules and hashed dependencies.
- ~~**`docker-compose.ghcr.yml`**~~ **Decided (phase 3): removed.** Docker installs are always a local build; phase 5 recreates it pointing at our own signed images by digest.
- ~~**Upstream merges:**~~ **Decided: edit the original Dockerfiles.** A conflict on an
  upstream merge forces a review of what upstream changed. Lock contents live in
  files upstream does not have (`requirements-runtime.lock`, `docker/playwright/`),
  so the Dockerfile only carries the lines that use them.
- **Registry:** local builds only, or publish signed images to the fork's ghcr.

## 7. Bumping the Debian snapshot

The snapshot freezes every apt package at one instant. **Security updates for
apt packages arrive only when `DEBIAN_SNAPSHOT` is bumped**. Since phase 5 every
final stage runs `apt-get upgrade` from the snapshot, so a bump also updates the
packages that came with the base image (glibc, openssl, ... of
`python:3.12-slim-bookworm`, `debian:bookworm-slim`); before that they changed only
when the base digest was bumped. `.github/workflows/pins.yml` does steps 1-3 and 5
every Monday (`scripts/bump-pins.sh`, `scripts/snapshot-diff.sh`) and opens a pull
request whose ci does step 4; Dependabot bumps the base digests. Bump by hand, with the
steps below or `scripts/bump-pins.sh -s <instant>`, whenever a Debian security advisory
(DSA/DLA) covers a package we ship.

1. Pick a UTC instant, format `YYYYMMDDTHHMMSSZ`, and check it is served:
   ```sh
   ts=20261219T000000Z
   for u in debian/$ts/dists/bookworm debian/$ts/dists/bookworm-updates \
            debian-security/$ts/dists/bookworm-security; do
     curl -fsSL -o /dev/null -w "%{http_code} $u\n" "http://snapshot.debian.org/archive/$u/InRelease"
   done
   ```
   Use an instant at or after the base images' own snapshot (their
   `/etc/apt/sources.list.d/debian.sources` names it in a comment).
2. Set the same value in every Dockerfile:
   ```sh
   sed -i "s/^ARG DEBIAN_SNAPSHOT=.*/ARG DEBIAN_SNAPSHOT=$ts/" \
     Dockerfile Dockerfile.runner Dockerfile.worker Dockerfile.egress-proxy egress-guard/Dockerfile
   ```
3. Re-resolve egress-guard's exact versions (apt-get fails on a version the
   snapshot does not have) and update `egress-guard/Dockerfile`:
   ```sh
   docker run --rm -v "$PWD/docker/apt-snapshot.sh:/s.sh:ro" debian:bookworm-slim@sha256:<digest> \
     sh -c "sh /s.sh $ts >/dev/null && apt-get update -qq && for p in bash dnsmasq-base iptables ipset tini iproute2; do \
            echo \$p=\$(apt-cache policy \$p | awk '/Candidate/{print \$2}'); done"
   ```
4. `scripts/check-supply-chain.sh`, then build every image
   (`docker compose build`, plus `-f docker-compose.egress.yml build egress-guard`)
   and run egress-guard's `selftest.sh` (command in its header).
5. Review what moved: `docker run --rm --entrypoint dpkg-query <image> -W` before and
   after, diffed. That diff is the supply-chain change of the bump.

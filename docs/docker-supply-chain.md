# Docker supply chain analysis

Goal: know where every byte that goes into the images we run comes from, and use
that as the basis for rewriting the Dockerfiles with verifiable provenance.

Survey of `main` at `7d0605d9`, 2026-12-06. Phases 1 and 2 (section 5) applied on branch
`hardening/docker-phase-1`, 2026-12-06; tables below reflect that state.

## 1. Images

| Image | Dockerfile | Bases | Role | Secrets? |
|---|---|---|---|---|
| `artex:local` (panel) | `Dockerfile` | `node:22-bookworm-slim`, `golang:1.26.11-bookworm`, `debian:bookworm-slim`, `python:3.12-slim-bookworm` | UI, API, orchestration, shared browser | **Yes**: LLM keys, Postgres password, JWT, `secret.key` |
| `artex-runner:local` | `Dockerfile.runner` | `golang`, `debian:bookworm-slim` | Creates containers through `docker.sock` | Runner token + **root on the host** |
| `artex-worker:local` | `Dockerfile.worker` | `golang`, `debian:bookworm-slim` | Runs the agent's commands | No |
| `artex-egress-proxy:local` | `Dockerfile.egress-proxy` | `golang`, `debian:bookworm-slim` | The worker's only way out | No |
| `artex-egress-guard:local` (optional) | `egress-guard/Dockerfile` | `debian:bookworm-slim` (was `alpine:3.20`, end-of-life) | Host firewall | `NET_ADMIN` + host network |
| `postgres:16-alpine` | none (pulled, by digest) | — | Database | Data of every task |
| `biniamfd/ghidra-headless-rest:1.2.1` (optional) | none (pulled) | unknown | Binary analysis | No |
| `ghcr.io/baarai/artex*` (optional) | none (pulled) | upstream build | Alternative to building locally | same as above |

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
| 4 | `Dockerfile:124-135` | nuclei, httpx, subfinder, katana, ffuf, dalfox | GitHub Releases | version + per-arch sha256 | strong |
| 5 | `Dockerfile:136` | sqlmap | GitHub (git clone) | tag + asserted commit | strong |
| 6 | `Dockerfile:156` | nuclei-templates | GitHub (git clone) | tag + asserted commit | strong |
| 7 | `Dockerfile`, `node-fetch` stage | Node 22.23.4 | nodejs.org | per-arch sha256 **and** OpenPGP signature of `SHASUMS256.txt.asc` by a release key pinned in `docker/node/` (phase 2) | strong |
| 8 | `Dockerfile:256` | bbot and its dependencies | PyPI | `requirements-bbot.lock` with `--require-hashes` | strong |
| 9 | every Debian stage that runs apt | `apt` packages | snapshot.debian.org at `DEBIAN_SNAPSHOT` | archive frozen at one instant, set once per Dockerfile; Debian GPG signature (phase 2; was deb.debian.org, no version) | strong |
| 10 | `egress-guard/Dockerfile` | dnsmasq-base, iptables, ipset, bash, tini, iproute2 | snapshot.debian.org | snapshot **and** exact package versions; Debian GPG signature (phase 2; was Alpine, no version) | strong |
| 11 | `Dockerfile:177` | requests, bs4, lxml, urllib3, pyyaml, jinja2, colorama, tqdm (+ certifi, charset-normalizer, idna, markupsafe, soupsieve) | PyPI | `requirements-runtime.lock` (13 packages, all files hashed), `--require-hashes --only-binary=:all:` | strong (phase 1; was weak) |
| 12 | `Dockerfile` (Playwright block) | `@playwright/mcp`, `@playwright/cli`, `playwright` | registry.npmjs.org | `docker/playwright/package-lock.json` (7 packages, `integrity` on each), `npm ci --ignore-scripts`; build asserts installed versions = Dockerfile ARGs | strong (phase 1; was weak) |
| 13 | `Dockerfile:298-299` | Chromium (2 builds) + system deps (`--with-deps`) | Playwright CDN + apt | no hash in the repo | weak |
| 14 | `Dockerfile:267` | `bbot -y --install-all-deps` | many (apt, pip, GitHub, git) through the bbot modules' Ansible tasks | **nothing pinned in the repo**; the Dockerfile comment itself says module extras are resolved at build time | **unknown** |
| 15 | `Dockerfile` (bbot block) | chromium (arm64 only) | apt, snapshot | snapshot (phase 2) | strong |

### Runtime / install

| # | Where | What | Origin | Verification |
|---|---|---|---|---|
| 16 | `docker-compose.ghcr.yml` | Prebuilt images | `ghcr.io/baarai` | tag (not digest); a Sigstore attestation exists but the compose file does not check it |
| 17 | `docker-compose.ghidra.yml` | Ghidra REST | `biniamfd/…` (an individual's Docker Hub account) | digest pinned, contents not audited |
| 18 | `install.sh:142` | Docker Engine | `curl get.docker.com \| sh` | weak |
| 19 | `install.sh:315` | Postgres | `postgres:16-alpine` | digest, same as `docker-compose.yml` (phase 1; was tag only) |

## 3. Risks, by priority

1. **`bbot --install-all-deps` (#14).** The biggest black box: it downloads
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
3. **Playwright's Chromium (#13).** A large binary with no pinned hash, also in the panel image.
4. ~~**`pip install` without hashes (#11).**~~ Fixed in phase 1.
5. **Offensive toolbox in the panel image.** hashcat, hydra, impacket, bbot,
   chromium and so on greatly widen the attack surface of the only image that
   holds secrets. The worker, where commands actually run under
   `ARTEX_SANDBOX=required`, has only the basics.
6. ~~**Unversioned apt/apk (#9, #10, #15).**~~ Fixed in phase 2 (Debian snapshot).
   Residuals: security fixes now arrive only when `DEBIAN_SNAPSHOT` is bumped
   (section 7), and packages preinstalled in a base image are not upgraded by the
   snapshot at all; they change only with the base image digest.
7. **Digests chosen upstream (#1, #4, #7).** The mechanism is strong, but the
   values came from the upstream author. They need one independent re-check.
8. **Third-party prebuilt images (#16, #17).** Full trust in someone else's build.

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
| 3 | Replace `bbot --install-all-deps` with explicit dependencies (or drop bbot); Chromium downloaded with a pinned sha256 | medium |
| 4 | Move the toolbox from the panel to the worker; end-to-end task testing | high |
| 5 | Fork CI: build, SBOM, scan, signing, publishing to the fork's registry | low |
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

## 6. Open decisions

- **Ghidra:** build the image ourselves or remove the overlay.
- **bbot:** keep it (requires auditing, module by module, what it installs) or remove it.
- ~~**Upstream merges:**~~ **Decided: edit the original Dockerfiles.** A conflict on an
  upstream merge forces a review of what upstream changed. Lock contents live in
  files upstream does not have (`requirements-runtime.lock`, `docker/playwright/`),
  so the Dockerfile only carries the lines that use them.
- **Registry:** local builds only, or publish signed images to the fork's ghcr.

## 7. Bumping the Debian snapshot

The snapshot freezes every apt package at one instant. **Security updates for
apt packages arrive only when `DEBIAN_SNAPSHOT` is bumped**, and packages already
in a base image (glibc, openssl, ... of `python:3.12-slim-bookworm`, `debian:bookworm-slim`)
change only when that image's digest is bumped. Bump both on a schedule
(e.g. every two weeks) and whenever a Debian security advisory (DSA/DLA) covers a
package we ship.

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

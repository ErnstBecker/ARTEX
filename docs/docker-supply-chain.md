# Docker supply chain analysis

Goal: know where every byte that goes into the images we run comes from, and use
that as the basis for rewriting the Dockerfiles with verifiable provenance.

Survey of `main` at `7d0605d9`, 2026-12-06.

## 1. Images

| Image | Dockerfile | Bases | Role | Secrets? |
|---|---|---|---|---|
| `artex:local` (panel) | `Dockerfile` | `node:22-bookworm-slim`, `golang:1.26.11-bookworm`, `debian:bookworm-slim`, `python:3.12-slim-bookworm` | UI, API, orchestration, shared browser | **Yes**: LLM keys, Postgres password, JWT, `secret.key` |
| `artex-runner:local` | `Dockerfile.runner` | `golang`, `debian:bookworm-slim` | Creates containers through `docker.sock` | Runner token + **root on the host** |
| `artex-worker:local` | `Dockerfile.worker` | `golang`, `debian:bookworm-slim` | Runs the agent's commands | No |
| `artex-egress-proxy:local` | `Dockerfile.egress-proxy` | `golang`, `debian:bookworm-slim` | The worker's only way out | No |
| `artex-egress-guard:local` (optional) | `egress-guard/Dockerfile` | `alpine:3.20` | Host firewall | `NET_ADMIN` + host network |
| `postgres:16-alpine` | none (pulled) | — | Database | Data of every task |
| `biniamfd/ghidra-headless-rest:1.2.1` (optional) | none (pulled) | unknown | Binary analysis | No |
| `ghcr.io/baarai/artex*` (optional) | none (pulled) | upstream build | Alternative to building locally | same as above |

Every Docker Hub base image is pinned by **sha256 digest**.
`docker-compose.bench.yml` references `Dockerfile.bench`, which **does not exist** in the repo.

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
| 7 | `Dockerfile:201` | Node 22.23.4 | nodejs.org | per-arch sha256 | strong |
| 8 | `Dockerfile:256` | bbot and its dependencies | PyPI | `requirements-bbot.lock` with `--require-hashes` | strong |
| 9 | every Debian image | `apt` packages | deb.debian.org | **no version**; Debian GPG signature | medium |
| 10 | `egress-guard/Dockerfile` | dnsmasq, iptables, ipset, bash, tini | dl-cdn.alpinelinux.org | **no version**; Alpine signature | medium |
| 11 | `Dockerfile:177` | requests, bs4, lxml, urllib3, pyyaml, jinja2, colorama, tqdm | PyPI | top-level version only; **transitive deps float, no hashes** | weak |
| 12 | `Dockerfile:296` | `@playwright/mcp`, `@playwright/cli`, `playwright` | registry.npmjs.org | top-level version only; `npm install -g` **does not use a lockfile**, so transitive deps are resolved at build time | weak |
| 13 | `Dockerfile:298-299` | Chromium (2 builds) + system deps (`--with-deps`) | Playwright CDN + apt | no hash in the repo | weak |
| 14 | `Dockerfile:267` | `bbot -y --install-all-deps` | many (apt, pip, GitHub, git) through the bbot modules' Ansible tasks | **nothing pinned in the repo**; the Dockerfile comment itself says module extras are resolved at build time | **unknown** |
| 15 | `Dockerfile:262` | chromium (arm64 only) | apt | no version | medium |

### Runtime / install

| # | Where | What | Origin | Verification |
|---|---|---|---|---|
| 16 | `docker-compose.ghcr.yml` | Prebuilt images | `ghcr.io/baarai` | tag (not digest); a Sigstore attestation exists but the compose file does not check it |
| 17 | `docker-compose.ghidra.yml` | Ghidra REST | `biniamfd/…` (an individual's Docker Hub account) | digest pinned, contents not audited |
| 18 | `install.sh:142` | Docker Engine | `curl get.docker.com \| sh` | weak |
| 19 | `install.sh:314` | Postgres | `postgres:16-alpine` | **tag only**, no digest (the compose file uses a digest) |

## 3. Risks, by priority

1. **`bbot --install-all-deps` (#14).** The biggest black box: it downloads
   binaries and packages during the build with nothing pinned here, and the
   result lands in the image that holds the secrets.
2. **Playwright `npm install -g` (#12).** Without a lockfile, a compromised
   transitive npm package (as in the 2025 npm worm attacks) enters the next build.
3. **Playwright's Chromium (#13).** A large binary with no pinned hash, also in the panel image.
4. **`pip install` without hashes (#11).** Same problem as npm, on a smaller scale.
5. **Offensive toolbox in the panel image.** hashcat, hydra, impacket, bbot,
   chromium and so on greatly widen the attack surface of the only image that
   holds secrets. The worker, where commands actually run under
   `ARTEX_SANDBOX=required`, has only the basics.
6. **Unversioned apt/apk (#9, #10, #15).** Authentic but not reproducible: two
   builds on the same day can produce different images.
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
| 1 | Re-check existing digests and sha256s; hashed lock for the runtime pip install; dedicated lockfile for Playwright (`npm ci` in its own directory); digest in `install.sh`; remove `docker-compose.bench.yml` | low |
| 2 | apt/apk from a fixed-date snapshot; check script in CI | low |
| 3 | Replace `bbot --install-all-deps` with explicit dependencies (or drop bbot); Chromium downloaded with a pinned sha256 | medium |
| 4 | Move the toolbox from the panel to the worker; end-to-end task testing | high |
| 5 | Fork CI: build, SBOM, scan, signing, publishing to the fork's registry | low |

## 6. Open decisions

- **Ghidra:** build the image ourselves or remove the overlay.
- **bbot:** keep it (requires auditing, module by module, what it installs) or remove it.
- **Upstream merges:** edit the original Dockerfiles (conflicts on every merge)
  or create our own variants (`Dockerfile.hardened`, …) and leave the originals untouched.
- **Registry:** local builds only, or publish signed images to the fork's ghcr.

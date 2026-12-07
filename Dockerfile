# syntax=docker/dockerfile:1
#
# Multi-stage build: `docker compose up -d --build` (or `docker build .`) produces
# the complete image from source. No prebuilt binary in the build context is needed,
# so a fresh `git clone` builds — dist/ is git-ignored and is no longer required.
#
#   frontend (web) -> Go binary with embedded UI (build) -> runtime image
#
# The Go binary is produced by build.sh with the same flags the release workflow's
# binaries job uses, so the image binary and the published release binary come from
# one source.

# apt resolves against snapshot.debian.org at this instant in every stage that installs
# Debian packages (docker/apt-snapshot.sh). Bump deliberately: security fixes arrive
# only when this moves. See docs/docker-supply-chain.md, "Bumping the Debian snapshot".
ARG DEBIAN_SNAPSHOT=20261207T000000Z

# ---------------------------------------------------------------- frontend ---
# Pinned to the Node 22 line the CI/release workflows use. On the build platform
# only; the frontend static export is architecture-independent.
FROM --platform=$BUILDPLATFORM node:22-bookworm-slim@sha256:be979e5523c76fa4d5ca4ebd3099078f220aa47ec39c48ad5b5df9314debd6eb AS web
ENV NEXT_TELEMETRY_DISABLED=1
WORKDIR /src/web
COPY web/package.json web/package-lock.json ./
# Cache mounts keep npm, Next.js and Go caches between builds, so an update
# recompiles only what changed. They are not part of the image.
RUN --mount=type=cache,target=/root/.npm npm ci --ignore-scripts
COPY web/ ./
RUN --mount=type=cache,target=/src/web/.next/cache npm run build:static

# ------------------------------------------------------------- Go binary ---
# Pinned to the exact Go release go.mod requires. The official image sets
# GOTOOLCHAIN=local, so a floating 1.26 tag that lags go.mod fails the build;
# bump this together with the go line in go.mod. The binary is CGO-free, so this
# stage runs on the build platform and cross-compiles to $TARGETARCH without QEMU.
FROM --platform=$BUILDPLATFORM golang:1.26.11-bookworm@sha256:ea47ee45f1284d60f9cc09cb2c3bb4f508c256b640bd8bb30342ff13d1adcb52 AS build
WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY . .
# Reuse the frontend built above; build.sh skips its own frontend step.
COPY --from=web /src/web/out ./server/webui/dist
ARG ARTEX_VERSION=dev
ARG ARTEX_REVISION=
ARG TARGETOS
ARG TARGETARCH
# Same flags as the release binaries job (ARTEX_COMPRESS=0, -trimpath,
# -X main.version), driven through build.sh so there is one build path.
RUN --mount=type=cache,target=/root/.cache/go-build \
    ARTEX_SKIP_FRONTEND=1 \
    ARTEX_SKIP_NPM_CI=1 \
    ARTEX_COMPRESS=0 \
    ARTEX_OUTPUT=/out/artex \
    ARTEX_BUILD_VERSION="${ARTEX_VERSION}" \
    ARTEX_REVISION="${ARTEX_REVISION}" \
    bash ./build.sh --target "${TARGETOS:-linux}/${TARGETARCH:-amd64}"

# --------------------------------------------------------------- chromium ---
# Chromium for the opt-in shared browser (server/sharedbrowser.go, ARTEX_SHARED_BROWSER):
# the only browser the panel process itself starts. Same build Playwright installed
# before (revision 1255, Chrome for Testing 159.0.8154.6), from the URLs playwright-core
# uses, verified against a sha256 pinned here per architecture. The amd64 zip is
# byte-identical on Google's chrome-for-testing-public bucket; Google publishes no
# linux-arm64 build, so arm64 has the Playwright CDN as its only source.
# No `playwright install`: nothing is fetched that is not named and hashed here.
FROM --platform=$BUILDPLATFORM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e AS chromium-fetch
ARG TARGETARCH
ARG DEBIAN_SNAPSHOT
ARG CHROMIUM_VERSION=159.0.8154.6
ARG CHROMIUM_SHA256_AMD64=370601106c1b5619aae5f06f7a3fdc60836486135934779461e2a208d777f596
ARG CHROMIUM_SHA256_ARM64=4a9ea5f9422e268fff9df19908365b6d1e92da154607d0f90c7138cf6c42ce38
RUN --mount=type=bind,source=docker/apt-snapshot.sh,target=/tmp/apt-snapshot.sh \
    sh /tmp/apt-snapshot.sh "$DEBIAN_SNAPSHOT" \
    && apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates curl unzip \
    && rm -rf /var/lib/apt/lists/*
RUN set -eux; \
    case "${TARGETARCH:-amd64}" in \
      amd64) path=linux64/chrome-linux64.zip; dir=chrome-linux64; want="$CHROMIUM_SHA256_AMD64" ;; \
      arm64) path=linux-arm64/chrome-linux-arm64.zip; dir=chrome-linux-arm64; want="$CHROMIUM_SHA256_ARM64" ;; \
      *) echo "unsupported architecture: ${TARGETARCH}" >&2; exit 1 ;; \
    esac; \
    [ -n "$want" ] || { echo "no pinned digest for chromium $path" >&2; exit 1; }; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 2 \
      "https://cdn.playwright.dev/builds/cft/${CHROMIUM_VERSION}/${path}" -o /tmp/chrome.zip; \
    got="$(sha256sum /tmp/chrome.zip | cut -d' ' -f1)"; \
    if [ "$want" != "$got" ]; then echo "checksum mismatch for chromium $path: want $want got $got" >&2; exit 1; fi; \
    mkdir -p /out/chromium; \
    unzip -q /tmp/chrome.zip -d /out/chromium; \
    test -x "/out/chromium/$dir/chrome"; \
    ln -s "$dir/chrome" /out/chromium/chrome

# ---------------------------------------------------------------- runtime ---
FROM python:3.12-slim-bookworm@sha256:44cf1793efa7c7a476bb0f2cff81443f4a072c90c1cb127e2924933daa3e8c64
ARG TARGETARCH
ARG DEBIAN_SNAPSHOT
# The panel image holds only what the panel process uses (docs/docker-supply-chain.md,
# phase 3). Agent commands run in the worker under ARTEX_SANDBOX=required, so the
# recon/offensive toolbox, its wordlists and the Python libraries for agent scripts
# live in Dockerfile.worker. In ARTEX_SANDBOX=off, agent commands run here and find
# only this image's base tools.
#
# ca-certificates: TLS from the panel (LLM APIs, webhooks). The rest is Chromium's
# runtime dependencies for the shared browser: the list `playwright install
# --with-deps chromium` installs on debian12 (playwright-core nativeDeps, "tools" +
# "chromium"), unchanged.
RUN --mount=type=bind,source=docker/apt-snapshot.sh,target=/tmp/apt-snapshot.sh \
    sh /tmp/apt-snapshot.sh "$DEBIAN_SNAPSHOT" \
    && apt-get update && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
      ca-certificates \
      libasound2 libatk-bridge2.0-0 libatk1.0-0 libatspi2.0-0 libcairo2 libcups2 \
      libdbus-1-3 libdrm2 libgbm1 libglib2.0-0 libnspr4 libnss3 libpango-1.0-0 \
      libx11-6 libxcb1 libxcomposite1 libxdamage1 libxext6 libxfixes3 libxkbcommon0 \
      libxrandr2 \
      xvfb fonts-noto-color-emoji fonts-unifont libfontconfig1 libfreetype6 \
      xfonts-scalable fonts-liberation fonts-ipafont-gothic fonts-wqy-zenhei \
      fonts-tlwg-loma-otf fonts-freefont-ttf \
    && rm -rf /var/lib/apt/lists/*
# Chromium for the shared browser, sha256-verified in the chromium-fetch stage.
# findChromium (server/sharedbrowser.go) takes ARTEX_BROWSER_EXECUTABLE first.
COPY --from=chromium-fetch /out/chromium/ /opt/chromium/
ENV ARTEX_BROWSER_EXECUTABLE=/opt/chromium/chrome
# Every shared library must resolve (ldd), always. The headless render needs Chromium's
# GPU and renderer child processes, which QEMU user-mode emulation cannot run (they die
# with SIGTRAP, then Chromium aborts); so a cross build (e.g. linux/arm64 on an amd64
# runner) skips only the render. Native builds of either architecture still render.
ARG BUILDARCH
RUN set -eux; \
    missing="$(ldd /opt/chromium/chrome | awk '/not found/{print $1}')"; \
    [ -z "$missing" ] || { echo "chromium is missing shared libraries: $missing" >&2; exit 1; }; \
    if [ "$TARGETARCH" = "$BUILDARCH" ]; then \
      /opt/chromium/chrome --headless=new --no-sandbox --disable-gpu --dump-dom about:blank >/dev/null; \
    else \
      echo "emulated build ($BUILDARCH -> $TARGETARCH): headless render skipped, shared libraries checked"; \
    fi; \
    /opt/chromium/chrome --version
WORKDIR /app
# A passwd and group entry for the agent executor (the default -exec-uid and
# -exec-gid, 10001). Agent processes and stdio MCP servers run as that uid, and
# programs that look their own user up refuse to start without an entry: ssh
# exits with "No user exists for uid 10001". The home is the executor home the
# server prepares under the data directory. A custom -exec-uid needs its own entry.
RUN groupadd --gid 10001 artex-exec \
    && useradd --uid 10001 --gid 10001 --no-create-home --home-dir /app/data/exec-home \
       --shell /usr/sbin/nologin artex-exec
# Binary compiled from source in the build stage above.
COPY --from=build /out/artex /app/artex
# Daemon startup script: relaunches the process after a crash and forwards SIGTERM
# to artex — docker stop only signals PID 1; without forwarding, artex never receives it,
# cannot shut down gracefully, and is hard-killed by SIGKILL after 10 seconds.
COPY start.sh /app/start.sh
RUN chmod 0711 /app \
    && chmod +x /app/artex /app/start.sh \
    && mkdir -p -m 0700 /app/keys \
    && chmod 0711 /root
# No setuid or setgid programs (su, passwd, mount, chromium's chrome_sandbox, ...): an
# agent process runs as the executor and must not regain root through one, even
# when the container runs without docker-compose.yml's no-new-privileges.
RUN find / -xdev -perm /6000 -type f -exec chmod a-s {} +
COPY skills/ /app/skills/
# Declared last: an ARG is part of the cache key of every RUN after it, and the
# revision changes on each commit, so declaring it earlier rebuilt the whole stage.
ARG ARTEX_VERSION=dev
ARG ARTEX_REVISION=
LABEL org.opencontainers.image.title="ARTEX" \
      org.opencontainers.image.version="${ARTEX_VERSION}" \
      org.opencontainers.image.revision="${ARTEX_REVISION}"
# persistence points: data/ (traffic index, task files, transcripts) and keys/ (jwt.key, secret.key, via ARTEX_JWT_KEY_DIR)
VOLUME ["/app/data", "/app/keys"]
EXPOSE 8787 8788
ENTRYPOINT ["/app/start.sh"]
CMD ["-addr", ":8787", "-proxy", ":8788"]

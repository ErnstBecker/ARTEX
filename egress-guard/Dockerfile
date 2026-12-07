# egress-guard: DNS-driven egress allowlist for the ARTEX network.
# Runs in the host network namespace (network_mode: host) with NET_ADMIN to manage
# an ipset + iptables rules in the DOCKER-USER chain. See README.md.
#
# Debian bookworm-slim by digest, packages from snapshot.debian.org at a fixed
# timestamp (apt-snapshot.sh, a byte-identical copy of docker/apt-snapshot.sh) and at
# exact versions. Was alpine:3.20, which is end-of-life: its packages get no fixes,
# and Alpine's CDN drops old builds, so supported branches cannot be pinned.
# Bump DEBIAN_SNAPSHOT and the versions together (docs/docker-supply-chain.md,
# "Bumping the Debian snapshot"); apt-get fails if a pinned version is not in the
# snapshot.
ARG DEBIAN_SNAPSHOT=20261207T000000Z
FROM debian:bookworm-slim@sha256:e67eeead736ff7bbe258ef088bff683635c561b1fcfefad0806c1df4ab49ce0e
ARG DEBIAN_SNAPSHOT
# dnsmasq-base is the daemon without the service scripts; iproute2 provides `ip`
# for selftest.sh (busybox supplied it on Alpine).
RUN --mount=type=bind,source=apt-snapshot.sh,target=/tmp/apt-snapshot.sh \
    sh /tmp/apt-snapshot.sh "$DEBIAN_SNAPSHOT" \
    && apt-get update && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
    && apt-get install -y --no-install-recommends \
      bash=5.2.15-2+b13 \
      dnsmasq-base=2.90-4~deb12u2 \
      iptables=1.8.9-2 \
      ipset=7.17-1 \
      tini=0.19.0-1+b3 \
      iproute2=6.1.0-3 \
    && rm -rf /var/lib/apt/lists/*
COPY entrypoint.sh /usr/local/bin/egress-guard
RUN chmod +x /usr/local/bin/egress-guard
ENTRYPOINT ["/usr/bin/tini", "--", "/usr/local/bin/egress-guard"]

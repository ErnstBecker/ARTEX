#!/usr/bin/env bash
# Prints one "name<TAB>path-or-MISSING" line per tool, then the Python import result.
# Mounted into an image by scripts/e2e/run.sh --images (or by hand):
#   docker run --rm --user 10001:10001 -e HOME=/tmp --entrypoint bash \
#     -v "$PWD/scripts/e2e/probe-image.sh:/probe.sh:ro" IMAGE /probe.sh
for t in nuclei httpx subfinder katana ffuf dalfox sqlmap bbot hydra hashcat nmap node playwright-cli playwright-mcp; do
  p="$(command -v "$t" 2>/dev/null)"; printf '%s\t%s\n' "$t" "${p:-MISSING}"
done
if out="$(python3 -c "import requests, bs4, lxml, yaml, jinja2" 2>&1)"; then printf 'python-libs\tOK\n'; else printf 'python-libs\tFAIL: %s\n' "$(printf '%s' "$out" | tail -1)"; fi

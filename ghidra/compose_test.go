package ghidra

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The bundled Ghidra overlay (a third-party image) was removed in the Docker
// supply-chain hardening (docs/docker-supply-chain.md, phase 3). The stock compose
// stack must not wire a sidecar in again, so the ghidra_* tools answer "not
// configured" there; an operator-run sidecar is still reachable via ARTEX_GHIDRA_URL.
func TestStockComposeHasNoGhidraSidecar(t *testing.T) {
	root := filepath.Join("..")
	if _, err := os.Stat(filepath.Join(root, "docker-compose.ghidra.yml")); err == nil {
		t.Fatal("docker-compose.ghidra.yml is back; it was removed on purpose (docs/docker-supply-chain.md)")
	}
	raw, err := os.ReadFile(filepath.Join(root, "docker-compose.yml"))
	if err != nil {
		t.Fatalf("read docker-compose.yml: %v", err)
	}
	for _, needle := range []string{"ARTEX_GHIDRA_URL", "ghidra-headless-rest"} {
		if strings.Contains(string(raw), needle) {
			t.Errorf("docker-compose.yml mentions %q; the stock stack ships no Ghidra sidecar", needle)
		}
	}
}

func TestFromEnvWithoutURLIsNotConfigured(t *testing.T) {
	t.Setenv("ARTEX_GHIDRA_URL", "")
	t.Setenv("ARTEX_GHIDRA_API_KEY", "")
	if c := FromEnv(); c.Configured() {
		t.Fatal("FromEnv with an empty ARTEX_GHIDRA_URL reports a configured client")
	}
}

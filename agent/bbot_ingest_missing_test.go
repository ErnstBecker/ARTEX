package agent

import (
	"context"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/Autumn-27/artex/db"
	actool "github.com/Autumn-27/norma/tool"
)

// The stock worker image ships no bbot (docs/docker-supply-chain.md, phase 3), so
// ingest_bbot on a path nothing wrote must say why, not only report ENOENT. Other
// open failures keep their plain message.
func TestIngestBbotMissingFileExplainsAbsence(t *testing.T) {
	f := newBbotConfinedFixture(t)
	tsx := NewToolSet(&db.ExplorationStore{}, "worker-1")
	tsx.SetAssetStore(&db.AssetStore{}, nil)
	tsx.SetWorkBase(f.base)
	tool := tsx.ingestBbot()
	tc := &actool.ToolContext{WorkingDir: f.runDir}
	call := func(path string) actool.Result {
		t.Helper()
		in, _ := json.Marshal(map[string]string{"path": path})
		res, err := tool.Call(context.Background(), in, tc)
		if err != nil {
			t.Fatalf("ingest_bbot(%q): %v", path, err)
		}
		return res
	}

	res := call("output.json")
	if !res.IsError || !strings.HasPrefix(res.Flatten(), "open: ") {
		t.Fatalf("missing file: got %q, want an open error", res.Flatten())
	}
	for _, want := range []string{"bbot is not installed in the stock worker image", "subfinder"} {
		if !strings.Contains(res.Flatten(), want) {
			t.Errorf("missing file: %q does not mention %q", res.Flatten(), want)
		}
	}

	// A directory is not "missing": no bbot hint.
	if err := os.MkdirAll(filepath.Join(f.runDir, "adir"), 0o755); err != nil {
		t.Fatal(err)
	}
	if res := call("adir"); !res.IsError || strings.Contains(res.Flatten(), "not installed") {
		t.Errorf("directory: got %q, want an open error without the bbot hint", res.Flatten())
	}
}

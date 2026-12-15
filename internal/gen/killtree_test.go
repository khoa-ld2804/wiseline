package gen

import (
	"context"
	"os"
	"os/exec"
	"path/filepath"
	"testing"
	"time"
)

// A timed-out generator must return near its timeout and take its whole
// tree down: it used to block until a background child holding stdout
// ended, and the child kept running after the generator was abandoned.
func TestRunCommandTimeoutKillsTree(t *testing.T) {
	if _, err := exec.LookPath("sh"); err != nil {
		t.Skip("needs sh")
	}
	dir := t.TempDir()
	start := time.Now()
	out := runCommand(context.Background(), []string{"sh", "-c", "(sleep 2; echo alive > marker) & sleep 15"}, dir, 300*time.Millisecond)
	if took := time.Since(start); took > 3*time.Second {
		t.Fatalf("timed-out generator blocked for %v", took)
	}
	if out != nil {
		t.Fatalf("timed-out generator returned output %q", out)
	}
	time.Sleep(3 * time.Second) // past the child's 2 s: it must be dead
	if _, err := os.Stat(filepath.Join(dir, "marker")); err == nil {
		t.Fatal("background child survived the timeout")
	}
}

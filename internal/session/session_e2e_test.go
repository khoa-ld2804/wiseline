package session

import (
	"bytes"
	"os"
	"os/exec"
	"strings"
	"testing"
	"time"

	"github.com/creack/pty"

	"github.com/natural-cupcake6472/wiseline/internal/config"
)

// End-to-end wrapped-bash test: a real PTY, a real bash, real keystrokes.
// Gated behind WIS_E2E=1 because it drives a live terminal session.
//
// The child process re-execs this test binary with WIS_CHILD_SESSION=1;
// TestHelperSession is the child entry point (classic re-exec pattern).
func TestWrappedBashGhost(t *testing.T) {
	if os.Getenv("WIS_E2E") == "" {
		t.Skip("set WIS_E2E=1 to run the interactive PTY e2e test")
	}
	if os.Getenv("WIS_CHILD_SESSION") == "1" {
		childSession()
		return
	}

	cmd := exec.Command(os.Args[0], "-test.run=TestWrappedBashGhost", "-test.v=false")
	cmd.Env = append(os.Environ(), "WIS_E2E=1", "WIS_CHILD_SESSION=1", "WISTERM_TESTING=1")
	ptmx, err := pty.StartWithSize(cmd, &pty.Winsize{Rows: 24, Cols: 80})
	if err != nil {
		t.Fatal(err)
	}
	defer ptmx.Close()

	// bash needs a moment to boot; the wrapped prompt is "> "
	var out bytes.Buffer
	done := make(chan struct{})
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := ptmx.Read(buf)
			if n > 0 {
				out.Write(buf[:n])
			}
			if err != nil {
				close(done)
				return
			}
		}
	}()
	time.Sleep(1200 * time.Millisecond)
	_, _ = ptmx.Write([]byte("git ch"))
	time.Sleep(2000 * time.Millisecond)

	captured := out.String()

	// Bash echoes per keystroke and the UI redraws between them, so "git ch"
	// is not contiguous in the byte stream — assert the pieces.
	if !strings.Contains(captured, "git") || !strings.Contains(captured, " ch") {
		t.Fatalf("echo missing; output so far:\n%q", head(captured, 2600))
	}
	if !strings.Contains(captured, "eckout") {
		t.Fatalf("ghost tail 'eckout' missing; output tail:\n%q", tail(captured, 900))
	}

	_, _ = ptmx.Write([]byte("\rexit\r"))

	// Give the wrapped session a moment to exit gracefully, then force
	// teardown so a wedged exit path can never hang the test run.
	exited := make(chan error, 1)
	go func() { exited <- cmd.Wait() }()
	select {
	case <-exited:
		// graceful exit confirmed
	case <-time.After(5 * time.Second):
		_ = cmd.Process.Kill()
		<-exited
		t.Log("wis: wrapped session did not exit within 5s of `exit` — forced kill (exit-path followup)")
	}
}

func childSession() {
	cfg := config.Default()
	cfg.UI = "hybrid"
	code := Run(cfg, "bash")
	os.Exit(code)
}

func tail(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[len(s)-n:]
}

func head(s string, n int) string {
	if len(s) <= n {
		return s
	}
	return s[:n]
}

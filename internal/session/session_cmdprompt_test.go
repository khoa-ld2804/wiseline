package session

import (
	"strings"
	"testing"

	"github.com/khoa-ld2804/wiseline/internal/term"
)

// cmd.exe's integration is pure environment: the OSC-6973 markers ride in
// through PROMPT (cmd cannot source an init script). These tests pin the
// composition the tracker's ST-terminated scanner consumes.

func TestCmdPromptDefault(t *testing.T) {
	// No user PROMPT: PS, CWDRAW ($P prints the cwd itself), plain $P$G,
	// PE — each OSC terminated with ST ($E\), cmd's only escape.
	got := cmdPrompt("")
	want := "$E]6973;PS$E\\" + "$E]6973;CWDRAW;$P$E\\" + "$P$G " + "$E]6973;PE$E\\"
	if got != want {
		t.Fatalf("cmdPrompt(\"\") = %q, want %q", got, want)
	}
	if !strings.HasPrefix(got, "$E]6973;PS") || !strings.HasSuffix(got, "$E]6973;PE$E\\") {
		t.Fatalf("markers missing: %q", got)
	}
}

func TestCmdPromptWrapsUserPrompt(t *testing.T) {
	// A user-set PROMPT renders verbatim between CWDRAW and PE.
	got := cmdPrompt("$P$G$_$D$T$G ")
	want := "$E]6973;PS$E\\" + "$E]6973;CWDRAW;$P$E\\" + "$P$G$_$D$T$G " + "$E]6973;PE$E\\"
	if got != want {
		t.Fatalf("cmdPrompt(user) = %q, want %q", got, want)
	}
}

func TestStripEnvKey(t *testing.T) {
	env := []string{"PATH=C:\\Windows", "prompt=$P$G", "TERM=xterm"}
	got := stripEnvKey(env, "PROMPT")
	want := []string{"PATH=C:\\Windows", "TERM=xterm"}
	if len(got) != len(want) {
		t.Fatalf("stripEnvKey len = %d (%v), want %d", len(got), got, len(want))
	}
	for i := range want {
		if got[i] != want[i] {
			t.Fatalf("stripEnvKey = %v, want %v", got, want)
		}
	}
	// unrelated keys survive, empty env survives
	if got := stripEnvKey(nil, "PROMPT"); len(got) != 0 {
		t.Fatalf("stripEnvKey(nil) = %v, want empty", got)
	}
}

// The tracker must actually see the markers cmd's PROMPT emits: cmd renders
// `$E` as ESC, `$P` as the cwd and `$G` as `>` — feed that through the real
// scanner and the OSC events must come out in order with the raw cwd
// payload, while the VISIBLE prompt (`C:\Users\dev> `) survives verbatim.
func TestCmdPromptMarkersSurviveScanner(t *testing.T) {
	rendered := strings.NewReplacer("$E", "\x1b", "$P", `C:\Users\dev`, "$G", ">").Replace(cmdPrompt(""))

	var sc term.Scanner
	clean, events := sc.ScanOrdered([]byte(rendered))
	if string(clean) != `C:\Users\dev> ` {
		t.Fatalf("visible prompt mangled, got %q", clean)
	}
	if len(events) != 3 {
		t.Fatalf("want 3 events (S,C,E), got %d: %+v", len(events), events)
	}
	if events[0].Event.Kind != 'S' || events[1].Event.Kind != 'C' || events[2].Event.Kind != 'E' {
		t.Fatalf("want S,C,E order, got %+v", events)
	}
	if events[1].Event.CWD != `C:\Users\dev` {
		t.Fatalf("CWDRAW payload = %q, want the raw path", events[1].Event.CWD)
	}
}

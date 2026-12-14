package term

import "testing"

// A simulated bash session: prompt paint wrapped in PS/PE markers, then the
// shell echoing what the user typed.
func feedSession(t *testing.T, chunks ...string) *Tracker {
	t.Helper()
	tr := NewTracker(24, 80)
	sc := Scanner{}
	for _, c := range chunks {
		clean, events := sc.ScanOrdered([]byte(c))
		tr.FeedOrdered(clean, events)
	}
	return tr
}

func TestPromptAnchorAndCommand(t *testing.T) {
	tr := feedSession(t,
		"\x1b]6973;PS\x07user@host:~$ \x1b]6973;PE\x07",
		"git ch",
	)
	st := tr.State()
	if st.Command != "git ch" {
		t.Fatalf("command %q", st.Command)
	}
	if st.CursorOffset != 6 {
		t.Fatalf("offset %d", st.CursorOffset)
	}
	if st.PromptEndCol != 13 {
		t.Fatalf("prompt end col %d", st.PromptEndCol)
	}
	if !tr.CursorAtCommandEnd() {
		t.Fatal("cursor should be at command end")
	}
	if got := tr.CommandBeforeCursor(); got != "git ch" {
		t.Fatalf("before cursor %q", got)
	}
}

func TestCwdMarker(t *testing.T) {
	tr := feedSession(t,
		"\x1b]6973;CWD;/home/khoale/caf\xc3\xa9\x07",
	)
	if tr.CWD() != "/home/khoale/café" {
		t.Fatalf("cwd %q", tr.CWD())
	}
}

func TestLineEditRewrite(t *testing.T) {
	// readline backspace redraw: \r, move right past the prompt, shorter
	// text, then erase-to-end.
	tr := feedSession(t,
		"\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
		"git checkut",
		"\r\x1b[2Cgit check\x1b[K",
	)
	st := tr.State()
	if st.Command != "git check" {
		t.Fatalf("command %q", st.Command)
	}
}

func TestCursorMidLine(t *testing.T) {
	// readline home (cursor to prompt end) then right one char.
	tr := feedSession(t,
		"\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
		"git ch",
		"\r\x1b[3C", // home then right one
	)
	st := tr.State()
	if st.Command != "git ch" {
		t.Fatalf("command %q", st.Command)
	}
	if st.CursorOffset != 1 {
		t.Fatalf("offset %d want 1", st.CursorOffset)
	}
	if tr.CursorAtCommandEnd() {
		t.Fatal("cursor is mid-line")
	}
	if got := tr.CommandBeforeCursor(); got != "g" {
		t.Fatalf("before cursor %q", got)
	}
}

func TestPromptScrollReanchor(t *testing.T) {
	// 5-row screen: fill it, prompt lands on the last row, then type past
	// the width so the line wraps and scrolls.
	tr := NewTracker(5, 10)
	sc := Scanner{}
	feed := func(s string) {
		clean, events := sc.ScanOrdered([]byte(s))
		tr.FeedOrdered(clean, events)
	}
	feed("\x1b]6973;PS\x07$ \x1b]6973;PE\x07")
	feed("abcdefgh") // fills the row: prompt(2)+8=10 cols, no wrap yet
	feed("ijkl")     // wraps to next row -> scrolls
	st := tr.State()
	if st.Command != "abcdefghijkl" {
		t.Fatalf("command %q", st.Command)
	}
	if st.CursorOffset != 12 {
		t.Fatalf("offset %d", st.CursorOffset)
	}
}

func TestAltScreenSuppressesAnchor(t *testing.T) {
	tr := feedSession(t,
		"\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
		"vim ",
		"\x1b[?1049h",
	)
	if !tr.TerminalAppActive() {
		t.Fatal("alt screen should mark terminal app active")
	}
	if tr.HasPromptAnchor() {
		t.Fatal("anchor should clear on alt-screen entry")
	}
}

func TestFallbackAnchor(t *testing.T) {
	// markerless shell: the session anchors at the cursor BEFORE the first
	// keystroke is forwarded (the cursor sits right after the prompt).
	tr := feedSession(t, "$ ")
	if !tr.WantsFallbackAnchor() {
		t.Fatal("markerless session should want a fallback anchor")
	}
	tr.SetFallbackAnchor()
	tr.process([]byte("ls"), nil)
	tr.refreshCommand()
	st := tr.State()
	if st.Command != "ls" {
		t.Fatalf("command %q", st.Command)
	}
}

func TestRowANSIRepaintsAttrs(t *testing.T) {
	tr := feedSession(t,
		"\x1b]6973;PS\x07$ \x1b]6973;PE\x07",
		"\x1b[31mred\x1b[0m plain",
	)
	row := tr.RowANSI(stRow(tr))
	if !contains(row, "\x1b[38;5;1mred") && !contains(row, "\x1b[31mred") {
		t.Fatalf("row ansi lost color: %q", row)
	}
	if !contains(row, "plain") {
		t.Fatalf("row ansi lost text: %q", row)
	}
}

func stRow(tr *Tracker) int { return tr.State().CursorRow }

func contains(s, sub string) bool {
	return len(s) >= len(sub) && (func() bool {
		for i := 0; i+len(sub) <= len(s); i++ {
			if s[i:i+len(sub)] == sub {
				return true
			}
		}
		return false
	})()
}

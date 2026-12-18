package render

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	"github.com/khoa-ld2804/wiseline/internal/term"
)

const (
	ps = "\x1b]6973;PS\x07"
	pe = "\x1b]6973;PE\x07"
)

// terminal pairs the tracker with a second screen standing in for the real
// terminal: it also receives what the renderer draws.
type terminal struct {
	tr   *term.Tracker
	real *term.Screen
}

func newTerminal(rows, cols int, output string) terminal {
	t := terminal{term.NewTracker(rows, cols), term.NewScreen(rows, cols)}
	var sc term.Scanner
	clean, events := sc.ScanOrdered([]byte(output))
	t.tr.FeedOrdered(clean, events)
	t.real.Feed(clean)
	return t
}

// diff lists the rows where the real terminal differs from the model.
func (t terminal) diff() (rows []int) {
	for r := range t.real.Rows() {
		for c := range t.real.Cols() {
			if t.real.CellAt(r, c) != t.tr.Screen().CellAt(r, c) {
				rows = append(rows, r)
				break
			}
		}
	}
	return rows
}

// An open popup never touches the prompt or the command, and closing it
// leaves the terminal exactly as it was.
func TestPopupLeavesNoTrace(t *testing.T) {
	lines := func(n int) string {
		var b strings.Builder
		for i := range n {
			fmt.Fprintf(&b, "line %d\r\n", i)
		}
		return b.String()
	}
	prompt := ps + "\x1b[32mkhoa@pc\x1b[0m:~$ " + pe
	cases := map[string]struct {
		cols   int
		output string
	}{
		"room below":          {80, lines(3) + prompt + "git "},
		"last row":            {80, lines(40) + prompt + "git "},
		"two rows below":      {80, lines(17) + prompt + "git "},
		"colour, tabs, wide":  {80, lines(30) + "a\tbb\tccc\r\n\x1b[1;31mred\x1b[0m x\r\n日本語日本語日本語日本語日本語\r\n\x1b[1mbold\x1b[22m thin\r\n" + prompt + "git "},
		"wrapped command":     {60, lines(40) + prompt + "git " + strings.Repeat("x", 80) + " "},
		"wrapped, room below": {60, prompt + "git " + strings.Repeat("x", 80) + " "},
		"cursor mid-command":  {60, prompt + "git " + strings.Repeat("x", 80) + "\r\x1b[A"},
		"two-line prompt":     {80, lines(40) + ps + "~/Projects\r\n> " + pe + "git "},
		"narrow":              {34, lines(40) + prompt + "git "},
	}
	for name, c := range cases {
		for n := 1; n <= 7; n++ {
			tm := newTerminal(24, c.cols, c.output)
			r := NewRenderer(DefaultConfig())
			first, last := tm.tr.PopupRegion()

			var out bytes.Buffer
			r.DrawPopup(&out, tm.tr, sugs(n), 0, nil, tm.tr.State().CursorCol, "")
			tm.real.Feed(out.Bytes())
			if !r.PopupVisible() || len(tm.diff()) == 0 {
				t.Fatalf("%s, %d items: no popup", name, n)
			}
			for _, row := range tm.diff() {
				if row >= first && row <= last {
					t.Errorf("%s, %d items: popup covers the command (row %d)", name, n, row)
				}
			}

			out.Reset()
			r.Clear(&out)
			tm.real.Feed(out.Bytes())
			if rows := tm.diff(); len(rows) > 0 {
				t.Errorf("%s, %d items: rows %v not restored", name, n, rows)
			}
		}
	}
}

// Above the prompt, the box sits right on top of it and covers no more rows
// than it has.
func TestPopupAboveTouchesPrompt(t *testing.T) {
	tm := newTerminal(24, 80, strings.Repeat("x\r\n", 40)+ps+"$ "+pe+"git ")
	var out bytes.Buffer
	NewRenderer(DefaultConfig()).DrawPopup(&out, tm.tr, sugs(2), 0, nil, tm.tr.State().CursorCol, "")
	tm.real.Feed(out.Bytes())
	if got := fmt.Sprint(tm.diff()); got != "[21 22]" {
		t.Fatalf("covered rows %s, want [21 22]", got)
	}
}

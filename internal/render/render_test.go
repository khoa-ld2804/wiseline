package render

import (
	"bytes"
	"fmt"
	"regexp"
	"strings"
	"testing"

	"github.com/mattn/go-runewidth"

	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

var ansiSeq = regexp.MustCompile(`\x1b\[[0-9;?]*[A-Za-z]`)

// stripANSI drops escape sequences, leaving what the row shows.
func stripANSI(s string) string { return ansiSeq.ReplaceAllString(s, "") }

func promptTracker(cols int, prompt string) *term.Tracker {
	tr := term.NewTracker(24, cols)
	sc := term.Scanner{}
	for _, c := range []string{"\x1b]6973;PS\x07" + prompt + "\x1b]6973;PE\x07", "git "} {
		clean, events := sc.ScanOrdered([]byte(c))
		tr.FeedOrdered(clean, events)
	}
	return tr
}

func sugs(n int) []spec.Suggestion {
	out := make([]spec.Suggestion, n)
	for i := range out {
		name, desc := fmt.Sprintf("item%d", i), fmt.Sprintf("About entry %d", i)
		out[i] = spec.Suggestion{Name: name, Description: &desc}
	}
	return out
}

func draw(cols int, s []spec.Suggestion, cursor int) string {
	return drawAt(cols, "$ ", s, cursor)
}

func drawAt(cols int, prompt string, s []spec.Suggestion, cursor int) string {
	var out bytes.Buffer
	tr := promptTracker(cols, prompt)
	NewRenderer(DefaultConfig()).DrawPopup(&out, tr, s, cursor, nil, tr.State().CursorCol, "")
	return out.String()
}

// firstRow is the first popup row ([0] is the move down to it).
func firstRow(got string) string { return strings.Split(got, "\x1b[1E")[1] }

// Moving past the first page must show the next page, not an empty box.
func TestPopupPagesThroughFullList(t *testing.T) {
	got := draw(100, sugs(12), 6)
	for _, want := range []string{"item5", "item6", "item9"} {
		if !strings.Contains(got, want) {
			t.Fatalf("page 2 missing %s", want)
		}
	}
	if strings.Contains(got, "item4 ") || strings.Contains(got, "item10") {
		t.Fatal("page 2 shows items from another page")
	}
}

// longPrompt leaves room for the description left of the list.
var longPrompt = strings.Repeat("x", 40) + "> "

// The description takes the left side when it fits there.
func TestPopupDescriptionLeftWhenItFits(t *testing.T) {
	row := firstRow(drawAt(120, longPrompt, sugs(3), 0))
	l, d := strings.Index(row, "item0"), strings.Index(row, "About entry 0")
	if d < 0 || l < d {
		t.Fatalf("want description then list on one row: %q", row)
	}
}

// Too little room left of the cursor: the description goes right.
func TestPopupDescriptionRightWhenLeftTooNarrow(t *testing.T) {
	row := firstRow(drawAt(93, `PS C:\Users\82427> `, sugs(3), 0))
	l, d := strings.Index(row, "item0"), strings.Index(row, "About entry 0")
	if l < 0 || d < l {
		t.Fatalf("want list then description on one row: %q", row)
	}
}

// Whichever side the description takes, the list's text starts at the
// cursor.
func TestPopupListTextAtCursor(t *testing.T) {
	for _, prompt := range []string{"$ ", `PS C:\Users\82427> `, longPrompt} {
		tr := promptTracker(120, prompt)
		var out bytes.Buffer
		NewRenderer(DefaultConfig()).DrawPopup(&out, tr, sugs(3), 0, nil, tr.State().CursorCol, "")
		row := firstRow(out.String())
		pad := strings.Count(row[:strings.Index(row, "│")], "\x1b[1C")
		textCol := pad + 1 // list first: its border, then its text
		if strings.Index(row, "About entry 0") < strings.Index(row, "item0") {
			textCol = pad + descriptionWidth + 1 // pane first, sharing the list's left border
		}
		if textCol != tr.State().CursorCol {
			t.Errorf("prompt %q: list text at column %d, cursor at %d", prompt, textCol, tr.State().CursorCol)
		}
	}
}

// Room for the full description on neither side (an 84-column window with
// a PowerShell prompt): the list stays at the cursor and the description
// narrows into the roomier side.
func TestPopupDescriptionNarrowsInsteadOfMovingTheList(t *testing.T) {
	tr := promptTracker(84, `PS C:\Users\82427> `)
	var out bytes.Buffer
	NewRenderer(DefaultConfig()).DrawPopup(&out, tr, sugs(3), 0, nil, tr.State().CursorCol, "")
	row := firstRow(out.String())
	l, d := strings.Index(row, "item0"), strings.Index(row, "About entry 0")
	if d < 0 || l < d {
		t.Fatalf("want the description left of the list: %q", row)
	}
	pad := strings.Count(row[:strings.Index(row, "│")], "\x1b[1C")
	paneCells := runewidth.StringWidth(stripANSI(row[strings.Index(row, "│"):strings.Index(row, "item0")]))
	if pad+paneCells != tr.State().CursorCol {
		t.Fatalf("list text at column %d, cursor at %d: %q", pad+paneCells, tr.State().CursorCol, row)
	}
	if paneCells-1 >= descriptionWidth {
		t.Fatalf("pane not narrowed: %d cells", paneCells)
	}
}

// List and description share one divider, on either side: three bars per
// row.
func TestPopupPanelsShareOneDivider(t *testing.T) {
	for _, out := range []string{draw(100, sugs(3), 0), drawAt(120, longPrompt, sugs(3), 0)} {
		if n := strings.Count(firstRow(out), "│"); n != 3 {
			t.Fatalf("%d bars in a side-by-side row, want 3: %q", n, firstRow(out))
		}
	}
}

// The popup fill covers every row and is reset after the box; "none" turns
// it off.
func TestPopupBackgroundFill(t *testing.T) {
	t.Setenv("COLORTERM", "truecolor")
	got := draw(100, sugs(3), 0)
	fill := "\x1b[48;2;38;38;38m"
	if strings.Count(firstRow(got), fill) < 2 || !strings.Contains(got, fill+"│\x1b[0m") && !strings.HasSuffix(strings.Split(got, "\x1b[u")[0], "\x1b[0m") {
		t.Fatalf("fill missing or not reset after the box: %q", firstRow(got))
	}
	cfg := DefaultConfig()
	cfg.Background = "none"
	var out bytes.Buffer
	tr := promptTracker(100, "$ ")
	NewRenderer(cfg).DrawPopup(&out, tr, sugs(3), 0, nil, tr.State().CursorCol, "")
	if strings.Contains(out.String(), "\x1b[48;2;38;38;38m") {
		t.Fatal(`"none" still fills the popup`)
	}
}

// The typed part of each suggestion is highlighted; the row keeps its
// background after it.
func TestPopupHighlightsTypedMatch(t *testing.T) {
	t.Setenv("COLORTERM", "truecolor")
	var out bytes.Buffer
	tr := promptTracker(100, "$ ")
	NewRenderer(DefaultConfig()).DrawPopup(&out, tr, sugs(3), 0, nil, tr.State().CursorCol, "IT")
	want := "\x1b[1;38;2;255;216;102mit\x1b[22;39mem1"
	if !strings.Contains(out.String(), want) {
		t.Fatalf("no highlight on the typed part: %q", out.String())
	}
}

// Narrow terminal: the description stacks under the list.
func TestPopupDescriptionStacksWhenNarrow(t *testing.T) {
	got := draw(60, sugs(3), 0)
	if strings.Index(got, "About entry 0") < strings.Index(got, "item2") {
		t.Fatal("description should come after the last list row")
	}
}

func withIcon(s spec.Suggestion, icon string) spec.Suggestion {
	s.Icon = &icon
	return s
}

// wis shows only icons the spec sets; no per-type icons are invented.
func TestIconForSpecIconsOnly(t *testing.T) {
	plain := spec.Suggestion{Name: "status", Type: spec.TypeSubcommand}
	for _, c := range []struct {
		s    spec.Suggestion
		nerd bool
		want string
	}{
		{plain, false, ""},
		{plain, true, ""},
		{withIcon(plain, "📦"), false, "📦️"},
		{withIcon(plain, "⚙️"), false, "⚙️"},
		{withIcon(plain, "fig://icon?type=folder"), false, "📁"},
		{withIcon(plain, "fig://icon?type=folder"), true, " "},
		{withIcon(plain, "fig://icon?type=weird"), false, ""},
		{withIcon(plain, "fig://template?badge=🔧"), false, ""},
		{withIcon(plain, "https://example.com/favicon.svg"), false, ""},
		{withIcon(plain, "data:image/png;base64,iVBOR"), false, ""},
		{withIcon(plain, "\u009b2J"), false, ""},
	} {
		if got := IconFor(c.s, c.nerd); got != c.want {
			t.Errorf("IconFor(%q, nerd=%v) = %q, want %q", *orEmpty(c.s.Icon), c.nerd, got, c.want)
		}
	}
}

func orEmpty(p *string) *string {
	if p == nil {
		e := ""
		return &e
	}
	return p
}

// No suggestion with an icon: no icon column at all. Some: rows without one
// get a blank slot so the names stay aligned.
func TestPopupIconColumn(t *testing.T) {
	if row := firstRow(draw(100, sugs(3), 0)); !strings.Contains(row, "item0") || strings.Contains(row, "  item0") {
		t.Fatalf("no icons: want the name right after the border: %q", row)
	}
	s := sugs(3)
	s[1] = withIcon(s[1], "📦")
	got := draw(100, s, 0)
	if !strings.Contains(got, "   item0") || !strings.Contains(got, "📦️ item1") {
		t.Fatalf("mixed: want a blank slot for item0 and the icon on item1: %q", got)
	}
}

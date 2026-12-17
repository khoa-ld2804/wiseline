package render

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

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
	NewRenderer(DefaultConfig()).DrawPopup(&out, tr, s, cursor, nil, tr.State().CursorCol)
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

// Room right of the cursor: the description sits right of the list.
// The description sits left of the list even when it would fit on the right.
func TestPopupDescriptionLeftEvenWithRoomRight(t *testing.T) {
	row := firstRow(draw(100, sugs(3), 0))
	l, d := strings.Index(row, "item0"), strings.Index(row, "About entry 0")
	if d < 0 || l < d {
		t.Fatalf("want description then list on one row: %q", row)
	}
}

// inshellisense's rule: no room right of the cursor (a PowerShell prompt in
// a 93-column window, like the reported one) puts the description LEFT of
// the list, which stays next to the cursor.
func TestPopupDescriptionLeftWhenNoRoom(t *testing.T) {
	row := firstRow(drawAt(93, `PS C:\Users\82427> `, sugs(3), 0))
	l, d := strings.Index(row, "item0"), strings.Index(row, "About entry 0")
	if d < 0 || l < d {
		t.Fatalf("want description then list on one row: %q", row)
	}
}

// List and description share one divider, on either side.
func TestPopupPanelsShareOneDivider(t *testing.T) {
	for _, out := range []string{draw(100, sugs(3), 0), drawAt(93, `PS C:\Users\82427> `, sugs(3), 0)} {
		if strings.Contains(out, borderEdge+borderEdge) || strings.Contains(out, "││") {
			t.Fatalf("two borders between the panels: %q", firstRow(out))
		}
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

package render

import (
	"bytes"
	"fmt"
	"strings"
	"testing"

	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

func promptTracker(cols int) *term.Tracker {
	tr := term.NewTracker(24, cols)
	sc := term.Scanner{}
	for _, c := range []string{"\x1b]6973;PS\x07$ \x1b]6973;PE\x07", "git "} {
		clean, events := sc.ScanOrdered([]byte(c))
		tr.FeedOrdered(clean, events)
	}
	return tr
}

func sugs(n int) []spec.Suggestion {
	out := make([]spec.Suggestion, n)
	for i := range out {
		name, desc := fmt.Sprintf("item%d", i), fmt.Sprintf("Description of item%d", i)
		out[i] = spec.Suggestion{Name: name, Description: &desc}
	}
	return out
}

func draw(cols int, s []spec.Suggestion, cursor int) string {
	var out bytes.Buffer
	NewRenderer(DefaultConfig()).DrawPopup(&out, promptTracker(cols), s, cursor, nil)
	return out.String()
}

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

// Wide terminal: the active description shares the first row with the list.
func TestPopupDescriptionSidePane(t *testing.T) {
	got := draw(100, sugs(3), 0)
	rows := strings.Split(got, "\x1b[1E") // [0] = before the move to row 1
	first := rows[1]
	if !strings.Contains(first, "item0") || !strings.Contains(first, "Description of item0") {
		t.Fatalf("description not beside the list: %q", first)
	}
}

// Narrow terminal: the description stacks under the list.
func TestPopupDescriptionStacksWhenNarrow(t *testing.T) {
	got := draw(60, sugs(3), 0)
	if strings.Index(got, "Description of item0") < strings.Index(got, "item2") {
		t.Fatal("description should come after the last list row")
	}
}

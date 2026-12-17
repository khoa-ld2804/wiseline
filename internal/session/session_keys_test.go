package session

import (
	"bytes"
	"strings"
	"testing"

	"github.com/khoa-ld2804/wiseline/internal/config"
	"github.com/khoa-ld2804/wiseline/internal/render"
	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/suggest"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

type fakePTY struct{ bytes.Buffer }

func (*fakePTY) Close() error { return nil }

// openPopup is a session at the last row of a 24x80 terminal with `git `
// typed and three suggestions showing.
func openPopup(t *testing.T) (*Session, *fakePTY) {
	t.Helper()
	p := &fakePTY{}
	s := &Session{
		cfg: config.Default(), pty: p,
		tracker:  term.NewTracker(24, 80),
		renderer: render.NewRenderer(render.DefaultConfig()),
	}
	s.handlePTY([]byte(strings.Repeat("out\r\n", 40) + "\x1b]6973;PS\x07$ \x1b]6973;PE\x07git "))
	s.applyResponse(suggestResponse{typed: "git ", completion: suggest.Completion{
		ActiveToken: &spec.CommandToken{},
		Suggestions: []spec.Suggestion{{Name: "add"}, {Name: "commit"}, {Name: "push"}},
	}})
	if !s.renderer.PopupVisible() {
		t.Fatal("no popup")
	}
	return s, p
}

const (
	up   = "\x1b[A"
	down = "\x1b[B"
)

func TestUpIsHistoryUntilPopupIsEntered(t *testing.T) {
	s, p := openPopup(t)
	s.handleKeys([]byte(up))
	if p.String() != up {
		t.Fatalf("shell got %q, want Up", p.String())
	}
	if s.renderer.PopupVisible() {
		t.Fatal("popup still drawn")
	}
	// the recalled line's own suggestions must not capture the next Up
	s.handlePTY([]byte("\r\x1b[K$ git st"))
	s.applyResponse(suggestResponse{typed: "git st", completion: suggest.Completion{
		ActiveToken: &spec.CommandToken{Token: "st"},
		Suggestions: []spec.Suggestion{{Name: "status"}},
	}})
	s.handleKeys([]byte(up + down))
	if p.String() != up+up+down {
		t.Fatalf("shell got %q, want Up Up Down", p.String())
	}
}

func TestDownEntersPopup(t *testing.T) {
	s, p := openPopup(t)
	s.handleKeys([]byte(down + down + up))
	if p.Len() != 0 || s.activeIdx != 1 {
		t.Fatalf("shell got %q, selected %d; want nothing, 1", p.String(), s.activeIdx)
	}
}

func TestEscOnlyClosesPopup(t *testing.T) {
	s, p := openPopup(t)
	s.handleKeys([]byte("\x1b"))
	if p.Len() != 0 || s.renderer.PopupVisible() {
		t.Fatalf("shell got %q, popup visible=%v", p.String(), s.renderer.PopupVisible())
	}
	s.handleKeys([]byte("\x1b"))
	if p.String() != "\x1b" {
		t.Fatal("a second Esc belongs to the shell")
	}
}

// A focus report while the popup is up goes to the shell and leaves the
// popup in charge of the next Tab.
func TestFocusReportKeepsPopup(t *testing.T) {
	s, p := openPopup(t)
	s.handleKeys([]byte("\x1b[O\x1b[I"))
	if p.String() != "\x1b[O\x1b[I" || !s.renderer.PopupVisible() {
		t.Fatalf("shell got %q, popup visible=%v", p.String(), s.renderer.PopupVisible())
	}
	p.Reset()
	s.handleKeys([]byte("\t"))
	if p.String() != "add " {
		t.Fatalf("Tab sent %q, want the accepted suggestion", p.String())
	}
}

func TestMsysToWindows(t *testing.T) {
	for in, want := range map[string]string{
		"/d/demo/shop": "D:/demo/shop", "/c": "C:/", "/c/": "C:/",
		"/usr/bin": "/usr/bin", "/": "/", "": "", `C:\Users`: `C:\Users`, "/1/x": "/1/x",
	} {
		if got := msysToWindows(in); got != want {
			t.Errorf("msysToWindows(%q) = %q, want %q", in, got, want)
		}
	}
}

func TestResizeSyncsCursorRow(t *testing.T) {
	s, p := openPopup(t)
	s.outBuf.Reset()
	s.resize(40, 80) // taller: scrollback rows come in above
	s.syncCursor()
	if got := s.outBuf.String(); !strings.HasSuffix(got, "\x1b[6n") {
		t.Fatalf("no cursor query in %q", got)
	}
	s.handleKeys([]byte("a\x1b[40;7Rb"))
	if p.String() != "ab" {
		t.Fatalf("shell got %q, want the keys without the report", p.String())
	}
	if row := s.tracker.State().CursorRow; row != 39 {
		t.Fatalf("cursor row %d, want 39", row)
	}
	if known := s.tracker.Screen().Known(); known != 16 {
		t.Fatalf("known %d, want 16", known)
	}
}

func TestNarrowingWithPopupRepaints(t *testing.T) {
	s, _ := openPopup(t)
	s.outBuf.Reset()
	s.resize(24, 30)
	real := term.NewScreen(24, 30)
	real.Feed([]byte("leftover box │\r\n│\r\n" + s.outBuf.String()))
	for r := range 24 {
		if got, want := real.RowText(r), s.tracker.Screen().RowText(r); got != want {
			t.Fatalf("row %d: %q, want %q", r, got, want)
		}
	}
}

// Wider, then narrower: the reply to the first query describes a size that is
// gone and must not move the model.
func TestStaleCursorReportIsIgnored(t *testing.T) {
	s, p := openPopup(t)
	s.resize(24, 100)
	s.syncCursor()
	s.resize(24, 60)
	s.syncCursor()
	s.handleKeys([]byte("\x1b[9;7R"))
	if row := s.tracker.State().CursorRow; row != 23 {
		t.Fatalf("stale report moved the cursor to row %d", row)
	}
	s.handleKeys([]byte("\x1b[24;7R"))
	if row := s.tracker.State().CursorRow; row != 23 || p.Len() != 0 {
		t.Fatalf("cursor row %d, shell got %q", row, p.String())
	}
}

// The first prompt can arrive before the background engine build finishes.
func TestPromptBeforeEngine(t *testing.T) {
	s, _ := openPopup(t) // openPopup has no engine: handlePTY must not panic
	s.handleKeys([]byte("\r"))
}

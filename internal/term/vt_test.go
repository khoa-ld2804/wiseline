package term

import (
	"strings"
	"testing"
)

func screenText(s *Screen) string {
	var rows []string
	for r := range s.Rows() {
		rows = append(rows, s.RowText(r))
	}
	return strings.TrimRight(strings.Join(rows, "\n"), "\n")
}

func TestResizeReflows(t *testing.T) {
	s := NewScreen(6, 10)
	s.Feed([]byte("abcdefghijkl\r\nxy\r\n$ cmd"))
	if moved := s.Resize(6, 6); moved != 0 {
		t.Fatalf("cursor moved %d rows", moved)
	}
	if got, want := screenText(s), "abcdef\nghijkl\nxy\n$ cmd"; got != want {
		t.Fatalf("narrow: %q, want %q", got, want)
	}
	if moved := s.Resize(6, 20); moved != -1 {
		t.Fatalf("widening joined two rows, cursor moved %d", moved)
	}
	if got, want := screenText(s), "abcdefghijkl\nxy\n$ cmd"; got != want {
		t.Fatalf("wide: %q, want %q", got, want)
	}
	s.Resize(2, 20)
	if got, want := screenText(s), "xy\n$ cmd"; got != want {
		t.Fatalf("short: %q, want %q", got, want)
	}
	if !s.ScrolledOff() {
		t.Fatal("a row left at the top")
	}
}

// The shell redraws the cursor's line relative to its old layout, so its
// rows stay put.
func TestResizeKeepsCursorLineRows(t *testing.T) {
	s := NewScreen(6, 10)
	s.Feed([]byte("$ 123456789012"))
	s.Resize(6, 5)
	if got, want := screenText(s), "$ 123\n9012"; got != want {
		t.Fatalf("%q, want %q", got, want)
	}
	if row, col := s.Cursor(); row != 1 || col != 4 {
		t.Fatalf("cursor %d,%d", row, col)
	}
}

func TestShiftMarksUnknownRows(t *testing.T) {
	s := NewScreen(6, 10)
	s.Feed([]byte("one\r\ntwo"))
	s.Shift(3)
	if row, _ := s.Cursor(); row != 4 || s.Known() != 3 || s.RowText(4) != "two" {
		t.Fatalf("cursor row %d, known %d, row 4 %q", row, s.Known(), s.RowText(4))
	}
	s.Feed([]byte("\r\n\r\n"))
	if s.Known() != 2 {
		t.Fatalf("scrolling moves unknown rows out: known %d", s.Known())
	}
	s.Feed([]byte("\x1b[2J"))
	if s.Known() != 0 {
		t.Fatal("a cleared screen is known")
	}
}

func TestAlternateScreenRestoresMain(t *testing.T) {
	s := NewScreen(4, 10)
	s.Feed([]byte("abcdefgh\r\n$ vi\x1b[?1049hfull\x1b[2Jscreen"))
	s.Resize(4, 5) // resized while the app runs
	s.Feed([]byte("\x1b[?1049l"))
	if got, want := screenText(s), "abcde\nfgh\n$ vi"; got != want {
		t.Fatalf("%q, want %q", got, want)
	}
}

func TestWideCharsTakeTwoCells(t *testing.T) {
	s := NewScreen(3, 8)
	s.Feed([]byte("日本x"))
	if _, col := s.Cursor(); col != 5 {
		t.Fatalf("cursor col %d, want 5", col)
	}
	if got := s.RowText(0); got != "日本x" {
		t.Fatalf("row %q", got)
	}
	s.Feed([]byte("\r\n日本語日本"))
	if !s.RowWrapped(1) || s.RowText(2) != "本" {
		t.Fatalf("5 wide chars wrap at 8 cells: row 2 %q", s.RowText(2))
	}
}

// Repainting a row keeps every column: blanks are not dropped.
func TestRowANSIKeepsColumns(t *testing.T) {
	s := NewScreen(1, 20)
	s.Feed([]byte("\x1b[1;32mab\x1b[0m\x1b[10Gc\x1b[2D\x1b[7md"))
	again := NewScreen(1, 20)
	again.Feed([]byte("oooooooooooooooooooo\r" + s.RowANSI(0, 0, 20)))
	for c := range 20 {
		if s.CellAt(0, c) != again.CellAt(0, c) {
			t.Fatalf("col %d: %+v, want %+v", c, again.CellAt(0, c), s.CellAt(0, c))
		}
	}
}

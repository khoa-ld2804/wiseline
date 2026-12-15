// Package render draws the UI over the passthrough terminal: grey ghost
// text after the cursor, and a boxed popup with a description pane.
package render

import (
	"io"
	"strings"

	"github.com/mattn/go-runewidth"

	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

// UI mode.
type Mode int

const (
	GhostUI Mode = iota
	PopupUI
	HybridUI
)

// Config drives rendering.
type Config struct {
	Mode             Mode
	MaxSuggestions   int
	UseNerdFont      bool
	BoxBorderStyle   string // "square" | "rounded"
	ActiveBackground string // hex like #7D56F4
}

// DefaultConfig matches upstream defaults.
func DefaultConfig() Config {
	return Config{Mode: HybridUI, MaxSuggestions: 5, BoxBorderStyle: "square", ActiveBackground: "#7D56F4"}
}

const (
	suggestionWidth   = 40
	minPopupWidth     = 12
	descriptionWidth  = 30
	descriptionHeight = 5
)

// Renderer tracks what it last drew so it can erase exactly that.
type Renderer struct {
	cfg Config

	ghostDrawn bool
	ghostSig   string

	popupDrawn bool
	popupRows  int
	popupAbove bool
	popupGap   int
	popupSig   uint64
	underlay   []string // row bytes captured beneath the popup
}

// NewRenderer builds a renderer.
func NewRenderer(cfg Config) *Renderer { return &Renderer{cfg: cfg} }

// ---- ghost text ----

// DrawGhost paints the dim tail after the cursor (caller verified the
// cursor is at command end). maxCells truncates by display width, never
// splitting a wide char.
func (r *Renderer) DrawGhost(out io.Writer, tail string, cursorCol, termCols int) {
	tail = term.Printable(tail)
	if tail == "" {
		return
	}
	maxCells := termCols - cursorCol
	if maxCells <= 0 {
		return
	}
	var b strings.Builder
	cells := 0
	for _, ch := range tail {
		w := runewidth.RuneWidth(ch)
		if cells+w > maxCells {
			break
		}
		b.WriteRune(ch)
		cells += w
	}
	if b.Len() == 0 {
		return
	}
	r.ghostDrawn = true
	r.ghostSig = tail
	w(out, term.SaveCursor)
	w(out, term.EraseLineRight)
	w(out, term.GreyFG)
	w(out, b.String())
	w(out, term.Reset)
	w(out, term.RestoreCursor)
}

// ClearGhost erases the ghost (only the ghost: nav keys must not wipe the
// typed characters ahead of the cursor).
func (r *Renderer) ClearGhost(out io.Writer) {
	if !r.ghostDrawn {
		return
	}
	r.ghostDrawn = false
	r.ghostSig = ""
	w(out, term.SaveCursor)
	w(out, term.EraseLineRight)
	w(out, term.RestoreCursor)
}

// Clear removes every drawn element (before forwarding shell output).
func (r *Renderer) Clear(out io.Writer) {
	r.ClearGhost(out)
	if r.popupDrawn {
		r.clearPopup(out)
	}
}

// GhostVisible reports a pending ghost.
func (r *Renderer) GhostVisible() bool { return r.ghostDrawn }

// ---- popup ----

// Placement decides above/below and how many rows the popup needs.
type Placement struct {
	Above     bool
	Gap       int
	MaxRows   int
	Available int
}

// PlacePopup picks direction: below when there is room, else the side with
// more room, protecting the whole prompt+command region.
func PlacePopup(cursorRow, promptFirstRow, commandLastRow, termRows, maxRows int) Placement {
	rowsBelow := termRows - (commandLastRow + 1)
	rowsAbove := promptFirstRow
	avail := maxRows
	if rowsBelow >= maxRows {
		return Placement{Above: false, MaxRows: maxRows, Available: avail}
	}
	if rowsAbove >= maxRows || rowsAbove > rowsBelow {
		return Placement{Above: true, Gap: 0, MaxRows: min(maxRows, rowsAbove), Available: avail}
	}
	return Placement{Above: false, Gap: 0, MaxRows: min(maxRows, rowsBelow), Available: avail}
}

// DrawPopup paints the suggestion box (+ description pane) and captures the
// underlay rows so Clear can repaint what was beneath.
func (r *Renderer) DrawPopup(
	out io.Writer,
	tr *term.Tracker,
	suggestions []spec.Suggestion,
	cursor int, // selected index
	argumentHint *string,
) {
	if len(suggestions) == 0 && argumentHint == nil {
		r.Clear(out)
		return
	}
	rows, cols := tr.Screen().Rows(), tr.Screen().Cols()
	if cols < minPopupWidth || rows < 3 {
		r.Clear(out)
		return
	}
	st := tr.State()
	first, last := tr.PopupRegion()
	placement := PlacePopup(st.CursorRow, first, last, rows, min(r.cfg.MaxSuggestions, 5)+2)

	sig := popupSignature(suggestions, cursor, argumentHint, placement)
	if sig == r.popupSig && r.popupDrawn {
		return
	}
	r.Clear(out)

	// active description (else argument hint) drives the description pane
	desc := ""
	if cursor >= 0 && cursor < len(suggestions) {
		if d := suggestionDescription(suggestions[cursor]); d != "" {
			desc = d
		}
	}
	if desc == "" && argumentHint != nil {
		desc = *argumentHint
	}

	gap := placement.Gap
	drawRows := placement.MaxRows
	if r.cfg.Mode == GhostUI || drawRows < 3 {
		return
	}

	r.popupDrawn = true
	r.popupAbove = placement.Above
	r.popupGap = gap
	r.popupRows = 0
	r.underlay = r.underlay[:0]

	// capture underlay BEFORE drawing (tracker's view = real screen state)
	firstCovered, lastCovered := coveredRows(st.CursorRow, drawRows, gap, placement.Above)
	for row := firstCovered; row <= lastCovered; row++ {
		r.underlay = append(r.underlay, tr.RowANSI(row))
	}

	w(out, term.CursorHide)
	w(out, term.SCOSave)
	if placement.Above {
		w(out, moveUp(gap+drawRows))
	} else {
		w(out, moveDown(gap+1))
	}

	// KEY: the description sits in a side pane right of the list when both
	// fit (as inshellisense draws it); narrow terminals stack it under the
	// list. Widths are rendered cells: padded() fills width-1, + 2 borders.
	listCells := min(suggestionWidth, cols) + 1
	descCells := descriptionWidth + 1
	side := desc != "" && len(suggestions) > 0 && cols >= listCells+descCells
	boxCells := min(suggestionWidth, cols-2) + 2
	if side {
		boxCells = listCells + descCells
	}
	// KEY: horizontal padding keeps the box at the cursor column (where the
	// user is typing), clamped so the box never overflows the right edge —
	// upstream emits this as repeated cursor-right before every row.
	padding := clampInt(st.CursorCol, 0, maxInt(cols-boxCells, 0))
	// KEY: inshellisense's rule (0.1.2 _calculatePadding): the list stays at
	// the cursor, the description goes right of it when both fit, else on
	// its left (a prompt-width cursor in a ~100-column window: left).
	swap := false
	if side {
		maxPadding := maxInt(cols-boxCells, 0)
		swap = st.CursorCol > maxPadding
		p := st.CursorCol
		if swap {
			p = maxInt(p-descCells, 0)
		}
		padding = min(p, maxPadding)
	}

	// KEY: page through the FULL list (paging inside the already-cut first
	// page showed nothing once the selection moved past it).
	per := maxVisible(drawRows)
	start := min(pageOf(cursor, per)*per, len(suggestions))
	visible := suggestions[start:min(start+per, len(suggestions))]
	// Over the full list, so names don't shift while paging.
	icons := hasIcons(suggestions, r.cfg.UseNerdFont)

	var descLines []string
	if desc != "" {
		descLines = wrapDescription(desc, cols)
	}
	rowIdx := 0
	if side {
		for i := range max(len(visible), min(len(descLines), per)) {
			list, pane := "", ""
			if i < len(visible) {
				list = suggestionRow(visible[i], start+i == cursor, cols, icons, r.cfg)
			}
			if i < len(descLines) {
				pane = borderRow(padded(descLines[i], descriptionWidth), descriptionWidth)
			}
			left, right, leftCells := list, pane, listCells
			if swap {
				left, right, leftCells = pane, list, descCells
			}
			if left == "" {
				left = sprintf("\x1b[%dC", leftCells) // that panel ended; skip its column
			}
			row := left + right
			r.popupRows++
			r.emitPopupRow(out, row, rowIdx, drawRows, padding)
			rowIdx++
		}
	} else {
		for i, s := range visible {
			r.popupRows++
			r.emitPopupRow(out, suggestionRow(s, start+i == cursor, cols, icons, r.cfg), rowIdx, drawRows, padding)
			rowIdx++
		}
		// description stacked under the suggestion box
		for _, line := range descLines {
			if rowIdx >= drawRows-1 {
				break
			}
			r.popupRows++
			r.emitPopupRow(out, borderedRow(line, descStyle, cols), rowIdx, drawRows, padding)
			rowIdx++
		}
	}
	w(out, term.SCORestore)
	w(out, term.CursorShow)
	r.popupSig = sig
}

func (r *Renderer) emitPopupRow(out io.Writer, row string, rowIdx, totalRows, padding int) {
	if rowIdx > 0 {
		w(out, moveDown(1))
	}
	w(out, strings.Repeat("\x1b[1C", padding))
	w(out, row)
}

func (r *Renderer) clearPopup(out io.Writer) {
	if !r.popupDrawn {
		return
	}
	r.popupDrawn = false
	r.popupSig = 0
	w(out, term.CursorHide)
	w(out, term.SCOSave)
	if r.popupAbove {
		w(out, moveUp(r.popupGap+r.popupRows))
	} else {
		w(out, moveDown(r.popupGap+1))
	}
	for i := range r.popupRows {
		if i > 0 {
			w(out, moveDown(1))
		}
		w(out, "\x1b[2K")
		if i < len(r.underlay) && r.underlay[i] != "" {
			// repaint what the popup covered, so the tracker's screen and
			// the real screen agree again
			w(out, "\r")
			w(out, r.underlay[i])
		}
	}
	w(out, term.SCORestore)
	w(out, term.CursorShow)
}

func coveredRows(cursorRow, drawRows, gap int, above bool) (first, last int) {
	if above {
		first = cursorRow - (gap + drawRows)
		return max(first, 0), cursorRow - 1
	}
	return cursorRow + gap + 1, cursorRow + gap + drawRows
}

// ---- row rendering ----

type rowStyle struct{ prefix, suffix string }

var (
	activeStyle = rowStyle{"", ""}
	descStyle   = rowStyle{"", ""}
)

func suggestionRow(s spec.Suggestion, active bool, cols int, icons bool, cfg Config) string {
	width := min(suggestionWidth, cols)
	label := s.Name
	if s.DisplayName != nil && *s.DisplayName != "" {
		label = *s.DisplayName
	}
	text := padded(label, width)
	if icons {
		// KEY: a fixed 3-cell lead (2-cell slot + space), whatever runewidth
		// makes of the glyph, so names line up with and without an icon.
		slot := IconFor(s, cfg.UseNerdFont)
		if slot == "" {
			slot = "  "
		}
		text = slot + " " + padded(label, width-3)
	}
	if active {
		return borderRow(activePrefix(cfg)+text+term.Reset+"\x1b[49m", width)
	}
	return borderRow(text, width)
}

func borderedRow(text string, style rowStyle, cols int) string {
	width := min(suggestionWidth, cols)
	return borderRow(padded(text, width), width)
}

func borderRow(body string, width int) string {
	return "\x1b[0m│" + body + "\x1b[0m│"
}

func activePrefix(cfg Config) string {
	r, g, b := hexToRGB(cfg.ActiveBackground)
	if isTruecolor() {
		return sprintf("\x1b[48;2;%d;%d;%dm", r, g, b)
	}
	return "\x1b[48;5;105m"
}

func padded(s string, width int) string {
	// truncate with … when too wide, pad with spaces to width
	cells := 0
	var b strings.Builder
	for _, ch := range term.Printable(s) {
		w := runewidth.RuneWidth(ch)
		if cells+w > width-1 {
			b.WriteString("…")
			cells++
			break
		}
		b.WriteRune(ch)
		cells += w
	}
	for cells < width-1 {
		b.WriteByte(' ')
		cells++
	}
	return b.String()
}

func wrapDescription(desc string, cols int) []string {
	width := min(descriptionWidth, max(cols-2, 4))
	var lines []string
	for _, para := range strings.Split(term.Printable(strings.ReplaceAll(desc, "\n", " ")), "  ") {
		words := strings.Fields(para)
		var cur string
		for _, w := range words {
			if cur == "" {
				cur = w
			} else if len(cur)+1+len(w) <= width-2 {
				cur += " " + w
			} else {
				lines = append(lines, cur)
				cur = w
			}
		}
		if cur != "" {
			lines = append(lines, cur)
		}
		if len(lines) >= descriptionHeight {
			break
		}
	}
	return lines
}

func suggestionDescription(s spec.Suggestion) string {
	if s.Description != nil {
		return *s.Description
	}
	return ""
}

func maxVisible(drawRows int) int { return max(drawRows-2, 1) }

func pageOf(cursor, per int) int {
	if per <= 0 {
		return 0
	}
	return cursor / per
}

func popupSignature(s []spec.Suggestion, cursor int, hint *string, p Placement) uint64 {
	var b strings.Builder
	for i, x := range s {
		b.WriteString(x.Name)
		b.WriteString(displayOf(x))
		b.WriteString(iconKeyOf(x))
		if i == cursor {
			b.WriteString("*")
		}
	}
	if hint != nil {
		b.WriteString(*hint)
	}
	b.WriteString(sprintf("%v", p))
	return hashOf(b.String())
}

func displayOf(s spec.Suggestion) string {
	if s.DisplayName != nil {
		return *s.DisplayName
	}
	return ""
}

func iconKeyOf(s spec.Suggestion) string {
	if s.Icon != nil {
		return *s.Icon
	}
	return ""
}

func moveUp(n int) string {
	if n <= 0 {
		return "\x1b[F"
	}
	return sprintf("\x1b[%dF", n)
}

func moveDown(n int) string {
	if n <= 0 {
		return "\x1b[E"
	}
	return sprintf("\x1b[%dE", n)
}

func clampInt(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

func maxInt(a, b int) int {
	if a > b {
		return a
	}
	return b
}

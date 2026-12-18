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
	Background       string // popup fill, hex like #262626; "" or "none": no fill
}

// DefaultConfig matches upstream defaults.
func DefaultConfig() Config {
	return Config{Mode: HybridUI, MaxSuggestions: 5, BoxBorderStyle: "square", ActiveBackground: "#7D56F4", Background: "#262626"}
}

const (
	suggestionWidth  = 40
	minPopupWidth    = 12
	descriptionWidth = 30
	// minDescriptionWidth: narrower than this, a side pane is no use and the
	// description goes under the list.
	minDescriptionWidth = 15
	descriptionHeight   = 5
)

// Renderer tracks what it last drew so it can erase exactly that.
type Renderer struct {
	cfg Config

	ghostDrawn bool
	ghostSig   string

	popupSig uint64
	popupTop int        // first popup row, relative to the cursor row
	underlay []underlay // what each popup row covers; empty = no popup
	// Where the popup was drawn, to tell whether later output left it alone.
	drawTop, drawRow, drawEpoch int
}

// underlay is the repaint of the cells one popup row covers.
type underlay struct {
	col, end int
	ansi     string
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
	r.clearPopup(out)
}

// PopupVisible reports a drawn popup.
func (r *Renderer) PopupVisible() bool { return len(r.underlay) > 0 }

// ForgetPopup drops the popup without erasing it: after a resize its rows
// have moved, so the caller repaints the screen instead.
func (r *Renderer) ForgetPopup() { r.popupSig, r.underlay = 0, nil }

// GhostVisible reports a pending ghost.
func (r *Renderer) GhostVisible() bool { return r.ghostDrawn }

// ---- popup ----

// Placement decides above/below and how many rows the popup may use.
type Placement struct {
	Above   bool
	MaxRows int
}

// PlacePopup picks direction: below when there is room, else the side with
// more room, protecting the whole prompt+command region. rowsAbove counts
// the rows above the prompt that can be repainted afterwards.
func PlacePopup(rowsAbove, commandLastRow, termRows, maxRows int) Placement {
	rowsBelow := termRows - (commandLastRow + 1)
	if rowsBelow >= maxRows || rowsBelow >= rowsAbove {
		return Placement{MaxRows: min(maxRows, rowsBelow)}
	}
	return Placement{Above: true, MaxRows: min(maxRows, rowsAbove)}
}

// PopupIntact: the popup is on screen and the shell output fed since it
// was drawn left its rows alone (same cursor row, no scroll or wipe, the
// covered cells unchanged), so it can stay up instead of flashing off and
// on around every echo.
func (r *Renderer) PopupIntact(tr *term.Tracker) bool {
	if !r.PopupVisible() {
		return false
	}
	scr := tr.Screen()
	if row, _ := scr.Cursor(); row != r.drawRow || scr.Epoch() != r.drawEpoch {
		return false
	}
	for i, u := range r.underlay {
		if scr.RowANSI(r.drawTop+i, u.col, u.end) != u.ansi {
			return false
		}
	}
	return true
}

// DrawPopup paints the suggestion box (+ description pane) and captures the
// underlay rows so Clear can repaint what was beneath. cursorCol is the
// text cursor's column: the list's text starts there. match is the word
// being typed; the part of each suggestion that matches it is highlighted.
func (r *Renderer) DrawPopup(
	out io.Writer,
	tr *term.Tracker,
	suggestions []spec.Suggestion,
	cursor int, // selected index
	argumentHint *string,
	cursorCol int,
	match string,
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
	placement := PlacePopup(first-tr.Screen().Known(), last, rows, min(r.cfg.MaxSuggestions, 5)+2)

	sig := popupSignature(suggestions, cursor, argumentHint, placement) ^ hashOf(sprintf("%d,%d,%d,%d,%s", cursorCol, first, last, st.CursorRow, match))
	if sig == r.popupSig && r.PopupVisible() {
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

	drawRows := placement.MaxRows
	if r.cfg.Mode == GhostUI || drawRows < 3 {
		return
	}

	// KEY: one predictable layout. The list's text starts at the cursor
	// (its border one cell left) and moves only at the right edge. The
	// description takes the left side when it fits there, else the right;
	// with room for neither, it narrows into the roomier side (left on a
	// tie), and below a usable width it goes under the list. Widths are
	// rendered cells: padded(w) fills w-1, + 2 borders, one shared with the
	// list; padding is emitted as cursor-right on every row.
	listCells := listWidth(cols) + 1
	listStart := clampInt(cursorCol-1, 0, maxInt(cols-listCells, 0))
	descW, swap := 0, false
	if desc != "" && len(suggestions) > 0 {
		roomLeft := listStart + 1 // pane cells left of the list, its right border shared
		roomRight := cols - listStart - listCells + 1
		switch {
		case roomLeft > descriptionWidth:
			descW, swap = descriptionWidth, true
		case roomRight > descriptionWidth:
			descW = descriptionWidth
		case roomLeft >= roomRight && roomLeft > minDescriptionWidth:
			descW, swap = roomLeft-1, true
		case roomRight > minDescriptionWidth:
			descW = roomRight - 1
		}
	}
	side := descW > 0
	descCells := descW + 1
	boxCells, padding := listCells, listStart
	if side {
		boxCells = listCells + descCells - 1 // one shared divider
		if swap {
			padding = listStart - descCells + 1
		}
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
		room := cols // stacked: the list's width
		if side {
			room = descW + 2
		}
		descLines = wrapDescription(desc, room)
	}
	bg := boxBackground(r.cfg)
	var box []string
	if side {
		for i := range max(len(visible), min(len(descLines), per)) {
			list, pane := "", ""
			if i < len(visible) {
				list = suggestionRow(visible[i], start+i == cursor, cols, icons, r.cfg, match)
			}
			if i < len(descLines) {
				pane = borderRow(padded(descLines[i], descW), bg)
			}
			left, right, leftCells := list, pane, listCells
			if swap {
				left, right, leftCells = pane, list, descCells
			}
			// KEY: one divider between the panels: the right one drops its left
			// border, unless the left panel has ended, then the right panel's
			// own border stands on the divider column.
			if left == "" {
				left = sprintf("\x1b[%dC", leftCells-1)
			} else {
				right = strings.TrimPrefix(right, rowEdge(bg))
			}
			box = append(box, left+right)
		}
	} else {
		for i, s := range visible {
			box = append(box, suggestionRow(s, start+i == cursor, cols, icons, r.cfg, match))
		}
		// description stacked under the suggestion box
		for _, line := range descLines {
			if len(box) >= drawRows-1 {
				break
			}
			box = append(box, borderedRow(line, cols, bg))
		}
	}
	if len(box) == 0 {
		return
	}

	// KEY: the box touches the prompt+command region and never enters it,
	// and it covers only as many rows as it has.
	top := last + 1
	if placement.Above {
		top = first - len(box)
	}
	r.popupTop = top - st.CursorRow
	w(out, term.CursorHide)
	w(out, term.SCOSave)
	w(out, moveRows(r.popupTop))
	for i, row := range box {
		from, to := tr.Screen().WideSpan(top+i, padding, padding+boxCells)
		r.underlay = append(r.underlay, underlay{from, to, tr.Screen().RowANSI(top+i, from, to)})
		if i > 0 {
			w(out, moveDown(1))
		}
		w(out, strings.Repeat("\x1b[1C", padding))
		w(out, row)
	}
	if bg != "" {
		w(out, term.Reset) // the fill must not reach the shell's own output
	}
	w(out, term.SCORestore)
	w(out, term.CursorShow)
	r.popupSig = sig
	r.drawTop, r.drawRow, r.drawEpoch = top, st.CursorRow, tr.Screen().Epoch()
}

// clearPopup repaints the covered cells, so the real screen and the
// tracker's screen agree again.
func (r *Renderer) clearPopup(out io.Writer) {
	if !r.PopupVisible() {
		return
	}
	w(out, term.CursorHide)
	w(out, term.SCOSave)
	w(out, moveRows(r.popupTop))
	for i, u := range r.underlay {
		if i > 0 {
			w(out, moveDown(1))
		}
		w(out, strings.Repeat("\x1b[1C", u.col))
		w(out, u.ansi)
	}
	w(out, term.SCORestore)
	w(out, term.CursorShow)
	r.ForgetPopup()
}

// ---- row rendering ----

func suggestionRow(s spec.Suggestion, active bool, cols int, icons bool, cfg Config, match string) string {
	width := listWidth(cols)
	label := s.Name
	if s.DisplayName != nil && *s.DisplayName != "" {
		label = *s.DisplayName
	}
	text := highlightMatch(padded(label, width), match)
	if icons {
		// KEY: a fixed 3-cell lead (2-cell slot + space), whatever runewidth
		// makes of the glyph, so names line up with and without an icon.
		slot := IconFor(s, cfg.UseNerdFont)
		if slot == "" {
			slot = "  "
		}
		text = slot + " " + highlightMatch(padded(label, width-3), match)
	}
	bg := boxBackground(cfg)
	if active {
		return borderRow(activePrefix(cfg)+text+term.Reset+bg, bg)
	}
	return borderRow(text, bg)
}

func borderedRow(text string, cols int, bg string) string {
	return borderRow(padded(text, listWidth(cols)), bg)
}

// listWidth leaves one column for the second border: a row is width+1
// cells, and one that wraps would push the whole screen down.
func listWidth(cols int) int { return min(suggestionWidth, cols-1) }

// highlightMatch marks the start of text that matches what was typed
// (case-insensitive), bold yellow. It ends with "normal weight, default
// foreground" only, so the row's background (fill or selection) stays.
func highlightMatch(text, match string) string {
	n := len([]rune(match))
	runes := []rune(text)
	if n == 0 || n > len(runes) || !strings.EqualFold(string(runes[:n]), match) {
		return text
	}
	on := "\x1b[1;38;5;221m"
	if isTruecolor() {
		on = "\x1b[1;38;2;255;216;102m"
	}
	return on + string(runes[:n]) + "\x1b[22;39m" + string(runes[n:])
}

// rowEdge opens and closes every bordered row; the reset in it drops any
// color the row set, and bg brings the popup fill back.
func rowEdge(bg string) string { return term.Reset + bg + "│" }

func borderRow(body, bg string) string {
	return rowEdge(bg) + body + rowEdge(bg)
}

// boxBackground is the popup fill's SGR, "" when there is none.
func boxBackground(cfg Config) string {
	hex := strings.TrimPrefix(cfg.Background, "#")
	if len(hex) != 6 || strings.Trim(strings.ToLower(hex), "0123456789abcdef") != "" {
		return "" // "none", empty or not a color
	}
	r, g, b := hexToRGB(hex)
	if isTruecolor() {
		return sprintf("\x1b[48;2;%d;%d;%dm", r, g, b)
	}
	return sprintf("\x1b[48;5;%dm", ansi256(r, g, b))
}

// ansi256 is the nearest xterm-256 color: the grey ramp for greys, else
// the 6x6x6 cube.
func ansi256(r, g, b int) int {
	if r == g && g == b {
		switch {
		case r < 8:
			return 16
		case r > 238:
			return 231
		}
		return 232 + (r-8+5)/10
	}
	q := func(v int) int {
		if v < 48 {
			return 0
		}
		if v < 115 {
			return 1
		}
		return (v - 35) / 40
	}
	return 16 + 36*q(r) + 6*q(g) + q(b)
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

// moveRows goes to column 0 of the row n below the cursor (above when
// negative; never the cursor's own row).
func moveRows(n int) string {
	if n < 0 {
		return moveUp(-n)
	}
	return moveDown(n)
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

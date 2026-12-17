package term

// Tracker feeds cleaned PTY bytes through the vt parser and maintains the
// answer to "what is on the current command line?" using the OSC 6973
// prompt markers.

type CmdState struct {
	// PromptStartRow is the first visible row of the whole prompt (popup
	// rows must stay outside this region).
	PromptStartRow int // -1 = unknown
	// PromptEndRow/Col anchor "start of command" on screen.
	PromptEndRow, PromptEndCol int // -1 = unknown
	// CommandLineStartRow is the logical line containing the anchor; a
	// wrapped prompt can start the line before PromptEndRow.
	CommandLineStartRow int // -1 = unknown
	CommandLastRow      int
	InPrompt            bool

	// Command is the whole current line (not just before the cursor).
	Command string
	// CursorOffset counts CHARACTERS (not cells) before the cursor.
	CursorOffset int
	CursorRow    int
	CursorCol    int
}

const unknown = -1

type Tracker struct {
	screen *Screen
	cwd    string
	state  CmdState

	scanner Scanner

	// sawPromptMarker: at least one PS ever arrived (ConPTY fallback gate).
	sawPromptMarker bool
	// sawPromptPaint: bytes arrived between PS and PE in the same chunk.
	sawPromptPaint bool
	// pendingPromptEnd defers anchoring until paint bytes update the screen.
	pendingPromptEnd bool
	// provisional: the PE anchor still follows the cursor. ConPTY can
	// deliver PE before the rest of the prompt paint (seen after a scroll:
	// `PS \r\n\n user@host\r PE \n$ `), so later paint moves the anchor
	// until the first forwarded key.
	provisional bool
	// typeahead: a key was forwarded while no prompt was anchored; its echo
	// after PE is command text, so that anchor must not follow the cursor.
	typeahead bool

	terminalAppActive bool
}

// NewTracker builds a tracker for the given geometry.
func NewTracker(rows, cols int) *Tracker {
	return &Tracker{
		screen: NewScreen(rows, cols),
		state: CmdState{
			PromptStartRow:      unknown,
			PromptEndRow:        unknown,
			PromptEndCol:        unknown,
			CommandLineStartRow: unknown,
		},
	}
}

// CWD returns the last OSC 6973 CWD value.
func (t *Tracker) CWD() string { return t.cwd }

// State returns the current command-line state snapshot.
func (t *Tracker) State() *CmdState { return &t.state }

// Screen exposes the vt screen (for popup underlay capture).
func (t *Tracker) Screen() *Screen { return t.screen }

// TerminalAppActive: a full-screen program owns the terminal.
func (t *Tracker) TerminalAppActive() bool { return t.terminalAppActive }

// HasPromptAnchor: is a PromptEnd anchored?
func (t *Tracker) HasPromptAnchor() bool { return t.state.PromptEndRow != unknown }

// WantsFallbackAnchor: should a keystroke anchor the command at the cursor?
// Only when no marker ever arrived (markerless shells) or PE is still
// waiting for its paint — otherwise the shell owns the terminal and drawing
// popups over a running program's output would be wrong.
func (t *Tracker) WantsFallbackAnchor() bool {
	return t.state.PromptEndRow == unknown && (!t.sawPromptMarker || t.pendingPromptEnd)
}

// SetFallbackAnchor anchors the prompt at the current cursor position (the
// user just started typing right after the prompt).
func (t *Tracker) SetFallbackAnchor() {
	r, c := t.screen.Cursor()
	t.state.PromptStartRow = t.logicalLineStart(r)
	t.state.PromptEndRow = r
	t.state.PromptEndCol = c
	t.state.CommandLineStartRow = t.logicalLineStart(r)
	t.state.CommandLastRow = t.logicalLineEnd(r)
	t.debugHook("fallback anchor at row=%d col=%d (sawMarker=%v)", r, c, t.sawPromptMarker)
}

// RemainingRows: rows below the cursor row (popup flip decision).
func (t *Tracker) RemainingRows() int {
	return t.screen.rows - (t.state.CursorRow + 1)
} // PopupRegion: inclusive rows occupied by prompt + command; popups must
// never draw over or clear outside this span.
func (t *Tracker) PopupRegion() (first, last int) {
	cursor := t.state.CursorRow
	first = cursor
	if t.state.PromptStartRow != unknown && t.state.PromptStartRow < first {
		first = t.state.PromptStartRow
	}
	last = t.state.CommandLastRow
	if cursor > last {
		last = cursor
	}
	last = min(last, t.screen.rows-1)
	return min(first, t.screen.rows-1), last
}

// CursorAtCommandEnd suppresses ghost redraws when the user moved the
// cursor into the middle of the line: cells ahead of the cursor are real
// typed characters, and ghost text would corrupt them.
func (t *Tracker) CursorAtCommandEnd() bool {
	if t.state.PromptEndRow == unknown {
		return true
	}
	return t.state.CursorOffset == len([]rune(t.state.Command))
}

// CommandBeforeCursor is the line prefix completions are computed from.
func (t *Tracker) CommandBeforeCursor() string {
	if t.state.CursorOffset == 0 {
		return ""
	}
	if t.CursorAtCommandEnd() {
		return t.state.Command
	}
	runes := []rune(t.state.Command)
	if t.state.CursorOffset >= len(runes) {
		return t.state.Command
	}
	return string(runes[:t.state.CursorOffset])
}

// Resize propagates a SIGWINCH to the headless parser.
func (t *Tracker) Resize(rows, cols int) {
	t.moveAnchors(t.screen.Resize(rows, cols))
}

// SyncRow lines the screen model up with the terminal, which reported its
// cursor n rows below where the model had it.
func (t *Tracker) SyncRow(n int) {
	t.screen.Shift(n)
	t.moveAnchors(n)
}

func (t *Tracker) moveAnchors(n int) {
	st := &t.state
	for _, row := range []*int{&st.PromptStartRow, &st.PromptEndRow, &st.CommandLineStartRow, &st.CommandLastRow} {
		if *row != unknown {
			*row = clamp(*row+n, 0, t.screen.rows-1)
		}
	}
	st.CursorRow, st.CursorCol = t.screen.Cursor()
}

// FeedOrdered processes one cleaned chunk with its marker events applied
// at their original offsets.
func (t *Tracker) FeedOrdered(bytes []byte, events []OffsetEvent) {
	prev := 0
	for _, ev := range events {
		off := min(max(ev.Offset, prev), len(bytes))
		t.process(bytes[prev:off], nil)
		t.process(nil, &ev.Event)
		prev = off
	}
	t.process(bytes[prev:], nil)
	t.refreshCommand()
}

// process feeds bytes (or one marker) into the screen + anchor machine.
func (t *Tracker) process(bytes []byte, ev *Event) {
	startsPrompt := ev != nil && ev.Kind == 'S'
	if startsPrompt {
		t.sawPromptMarker = true
		cr, _ := t.screen.Cursor()
		t.state.PromptStartRow = cr
	}
	if t.state.InPrompt && len(bytes) > 0 {
		t.sawPromptPaint = true
	}
	if len(bytes) > 0 {
		t.screen.Feed(bytes)
	}
	if t.screen.Alternate() {
		if !t.terminalAppActive {
			t.clearAnchor()
		}
		t.terminalAppActive = true
	} else if startsPrompt {
		t.terminalAppActive = false
	}

	if len(bytes) > 0 {
		switch {
		case t.pendingPromptEnd:
			// A deferred PE from a previous chunk: cursor now reflects the paint.
			t.pendingPromptEnd = false
			t.anchorAtCursor()
		case t.provisional:
			t.anchorAtCursor()
		}
	}

	if ev == nil {
		return
	}
	switch ev.Kind {
	case 'S':
		t.state.InPrompt = true
		t.state.PromptEndRow = unknown
		t.state.PromptEndCol = unknown
		t.state.CommandLineStartRow = unknown
		t.state.Command = ""
		t.pendingPromptEnd = false
		t.provisional = false
		t.sawPromptPaint = len(bytes) > 0
		psr, psc := t.screen.Cursor()
		t.debugHook("PS marker: cursor row=%d col=%d", psr, psc)
	case 'E':
		t.state.InPrompt = false
		if t.sawPromptPaint {
			// Paint already processed: snapshot now. Deferring would anchor
			// after any typeahead echo in the next chunk.
			t.debugHook("PE: anchoring now (paint seen)")
			t.anchorAtCursor()
		} else {
			// Markers can arrive before the paint bytes: defer.
			t.debugHook("PE: deferring (no paint seen yet)")
			t.pendingPromptEnd = true
		}
	case 'C':
		t.cwd = ev.CWD
	}
}

func (t *Tracker) anchorAtCursor() {
	r, c := t.screen.Cursor()
	t.state.PromptEndRow = r
	t.state.PromptEndCol = c
	t.state.CommandLineStartRow = t.logicalLineStart(r)
	t.provisional = !t.typeahead
	t.typeahead = false
	t.debugHook("anchor PE at row=%d col=%d lineText=%q", r, c, t.screen.RowText(r))
}

// NoteKey records that the session forwarded input to the shell: the
// anchor stops following the cursor. A key sent while no prompt is anchored
// (and no full-screen app owns the terminal) is typeahead.
func (t *Tracker) NoteKey() {
	if t.state.PromptEndRow == unknown && !t.terminalAppActive {
		t.typeahead = true
	}
	t.provisional = false
}

// DebugHook lets the session observe tracker state changes when triaging
// live issues (set under WIS_DEBUG).
var DebugHook func(format string, args ...any)

func (t *Tracker) debugHook(format string, args ...any) {
	if DebugHook != nil {
		DebugHook(format, args...)
	}
}

func (t *Tracker) clearAnchor() {
	t.state.PromptEndRow = unknown
	t.state.PromptEndCol = unknown
	t.state.CommandLineStartRow = unknown
	t.state.Command = ""
	t.state.CursorOffset = 0
	t.provisional = false
}

// refreshCommand re-extracts the command line from the screen. Called once
// per chunk.
//
// KEY: the screen scrolls when you type past the bottom row, so the stored
// anchor goes stale. The logical line's first row (found by walking up
// through wrapped rows) tells exactly how far it scrolled — re-anchor.
func (t *Tracker) refreshCommand() {
	curRow, curCol := t.screen.Cursor()
	t.state.CursorRow, t.state.CursorCol = curRow, curCol

	if t.state.PromptEndRow == unknown || t.state.PromptEndCol == unknown {
		t.state.Command = ""
		t.state.CursorOffset = 0
		return
	}

	firstRow := t.logicalLineStart(curRow)
	lineStart := t.state.CommandLineStartRow
	if lineStart == unknown {
		lineStart = t.state.PromptEndRow
	}

	pr := t.state.PromptEndRow
	switch {
	case firstRow < lineStart:
		// Screen scrolled: move the anchor up with the line.
		scrolled := lineStart - firstRow
		t.state.PromptEndRow = max(pr-scrolled, 0)
		t.state.CommandLineStartRow = firstRow
		if t.state.PromptStartRow != unknown {
			t.state.PromptStartRow = max(t.state.PromptStartRow-scrolled, 0)
		}
		pr = t.state.PromptEndRow
	case firstRow > lineStart:
		// Cursor on a different logical line: stale anchor (nested shell
		// without our integration). Drop it and wait for a real PE.
		t.clearAnchor()
		return
	}

	pc := t.state.PromptEndCol
	if pc > t.screen.cols {
		t.clearAnchor()
		return
	}

	lastRow := t.logicalLineEnd(pr)
	t.state.CommandLastRow = lastRow

	// Extract the whole line, prompt column onward.
	// KEY: cell-based extraction (RowRange) — the rendered string is UTF-8
	// and cannot be sliced by column index.
	var b []rune
	b = append(b, []rune(t.screen.RowRange(pr, pc, t.screen.cols))...)
	for r := pr + 1; r < lastRow; r++ {
		b = append(b, []rune(t.screen.RowRange(r, 0, t.screen.cols))...)
	}
	if lastRow != pr {
		b = append(b, []rune(t.screen.RowRange(lastRow, 0, t.screen.cols))...)
	}

	// Cursor offset counted in CHARS (wide chars are 1 char, 2 cells).
	charCount := func(row, from, to int) int {
		n := 0
		to = min(to, t.screen.cols)
		for c := from; c < to; c++ {
			cell := t.screen.CellAt(row, c)
			if cell.Ch != 0 && cell.Ch != wideTail {
				n++
			}
		}
		return n
	}
	var offset int
	if curRow == pr {
		offset = charCount(pr, pc, curCol)
	} else {
		offset = charCount(pr, pc, t.screen.cols)
		for r := pr + 1; r < curRow; r++ {
			offset += charCount(r, 0, t.screen.cols)
		}
		offset += charCount(curRow, 0, curCol)
	}

	cmd := string(b)
	// The row is blank-padded; trim trailing spaces but never past the
	// cursor — a trailing space the user typed (git ) is indistinguishable
	// from padding except by cursor position.
	typedLen := len([]rune(strings_TrimRightSpaces(cmd)))
	keep := max(typedLen, offset)
	if keep > len([]rune(cmd)) {
		keep = len([]rune(cmd))
	}
	runes := []rune(cmd)
	t.state.Command = string(runes[:keep])
	t.state.CursorOffset = min(offset, len([]rune(t.state.Command)))
}

func strings_TrimRightSpaces(s string) string {
	i := len(s)
	for i > 0 && (s[i-1] == ' ' || s[i-1] == '\t') {
		i--
	}
	return s[:i]
}

// logicalLineStart walks up through rows that wrap into their successor.
func (t *Tracker) logicalLineStart(row int) int {
	first := row
	for first > 0 && t.screen.RowWrapped(first-1) {
		first--
	}
	return first
}

// logicalLineEnd walks down through wrapped rows.
func (t *Tracker) logicalLineEnd(row int) int {
	last := row
	for last+1 < t.screen.rows && t.screen.RowWrapped(last) {
		last++
	}
	return last
}

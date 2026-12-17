// Package term tracks the wrapped shell's screen: a minimal headless vt100
// parser plus the prompt-marker state machine that answers "what is on the
// current command line?".
//
// KEY: we do not parse PS1 or guess prompt shapes. The shell integration
// script emits OSC 6973 markers around the prompt (PS/PE) and for the cwd,
// we strip them from the stream before it reaches this parser, and anchor
// "start of command" at the cursor position when PE fires.
package term

import (
	"fmt"
	"strings"

	"github.com/mattn/go-runewidth"
)

func sprintf(format string, args ...any) string { return fmt.Sprintf(format, args...) }

// Attr is one cell's rendition state (fg/bg palette index or 24-bit color).
type Attr struct {
	Fg, Bg  uint32
	Bold    bool
	Dim     bool
	Under   bool
	Inverse bool
	HasFg   bool
	HasBg   bool
	Is24bit bool
}

// wideTail is the content of the right half of a wide char; 0 is a blank.
const wideTail rune = -1

// Cell is one screen cell.
type Cell struct {
	Ch   rune
	Attr Attr
}

// Screen is a minimal vt100 grid with wrap + scroll-region support.
type Screen struct {
	rows, cols int
	cells      [][]Cell
	wrapped    []bool // row continues into row+1 (autowrap happened)

	curRow, curCol     int
	savedRow, savedCol int
	visible            bool

	altScreen bool
	savedMain *Screen // main screen snapshot while alt is active

	// known is the first row whose content the grid really holds: a taller
	// terminal pulls scrollback lines in above it that wis never saw.
	known int
	// scrolledOff: rows left at the top, so a resize can bring some back.
	scrolledOff bool
	// epoch bumps whenever rows move or are wiped wholesale (scroll, line
	// insert/delete, erase display, alt switch, resize, shift): anything
	// drawn over the screen at an older epoch may sit on the wrong rows.
	epoch int

	// scroll region
	top, bottom int

	// curAttr is the current SGR rendition applied to newly written cells.
	curAttr Attr

	pending []byte // incomplete escape / utf-8 carried across feeds
}

// NewScreen creates a screen of the given geometry (degenerate sizes are
// clamped to 1 so a resize race can never produce a zero-row grid).
func NewScreen(rows, cols int) *Screen {
	rows = max(rows, 1)
	cols = max(cols, 1)
	s := &Screen{rows: rows, cols: cols, visible: true}
	s.alloc()
	s.top, s.bottom = 0, rows-1
	return s
}

func (s *Screen) alloc() {
	s.cells = make([][]Cell, s.rows)
	s.wrapped = make([]bool, s.rows)
	for r := range s.rows {
		s.cells[r] = make([]Cell, s.cols)
	}
}

// Rows / Cols expose geometry.
func (s *Screen) Rows() int { return s.rows }
func (s *Screen) Cols() int { return s.cols }

// Cursor returns the current cursor position.
func (s *Screen) Cursor() (row, col int) { return s.curRow, s.curCol }

// Alternate reports whether a full-screen app owns the terminal.
func (s *Screen) Alternate() bool { return s.altScreen }

// RowWrapped reports whether row continues into its successor.
func (s *Screen) RowWrapped(row int) bool {
	if row < 0 || row >= s.rows-1 {
		return false
	}
	return s.wrapped[row]
}

// CellAt returns one cell (zero value if out of bounds).
func (s *Screen) CellAt(row, col int) Cell {
	if row < 0 || row >= s.rows || col < 0 || col >= s.cols {
		return Cell{}
	}
	return s.cells[row][col]
}

// Known is the first row whose content the grid holds; the rows above it
// must not be covered, since they could not be repainted.
func (s *Screen) Known() int { return s.known }

// ScrolledOff reports whether the terminal holds scrollback rows.
func (s *Screen) ScrolledOff() bool { return s.scrolledOff }

// Epoch counts wholesale row changes (see the field).
func (s *Screen) Epoch() int { return s.epoch }

// Resize changes the geometry the way terminals do: wrapped lines reflow,
// and rows that no longer fit leave at the top. It returns how many rows
// the cursor moved.
//
// KEY: the cursor's own line keeps its rows (cut at the new width). The
// shell redraws it after SIGWINCH by moving relative to its OLD layout.
func (s *Screen) Resize(rows, cols int) int {
	s.epoch++
	rows, cols = max(rows, 1), max(cols, 1)
	s.savedRow, s.savedCol = min(s.savedRow, rows-1), min(s.savedCol, cols-1)
	if s.altScreen {
		if s.savedMain != nil {
			s.savedMain.Resize(rows, cols)
		}
		s.rows, s.cols = rows, cols
		s.top, s.bottom = 0, rows-1
		s.alloc() // full-screen apps repaint themselves
		s.curRow, s.curCol = min(s.curRow, rows-1), min(s.curCol, cols-1)
		return 0
	}

	first, last := s.curRow, s.curRow
	for first > 0 && s.wrapped[first-1] {
		first--
	}
	for last < s.rows-1 && s.wrapped[last] {
		last++
	}
	end := last
	for r := last + 1; r < s.rows; r++ {
		if len(trimBlank(s.cells[r])) > 0 {
			end = r
		}
	}

	var grid [][]Cell
	var wrapped []bool
	add := func(cells []Cell, wraps bool) {
		row := make([]Cell, cols)
		copy(row, cells)
		grid, wrapped = append(grid, row), append(wrapped, wraps)
	}
	cursor, known := 0, 0
	for r := 0; r <= end; {
		if r == s.known {
			known = len(grid)
		}
		if r >= first && r <= last {
			if r == s.curRow {
				cursor = len(grid)
			}
			add(s.cells[r][:min(cols, s.cols)], s.wrapped[r])
			r++
			continue
		}
		var line []Cell
		for more := true; more; r++ {
			line = append(line, trimBlank(s.cells[r])...)
			more = s.wrapped[r] && r < end
		}
		for len(line) > cols {
			n := cols
			if line[n].Ch == wideTail && n > 1 {
				n-- // a wide char never splits across rows
			}
			add(line[:n], true)
			line = line[n:]
		}
		add(line, false)
	}

	drop := min(max(len(grid)-rows, 0), cursor)
	before := s.curRow
	s.rows, s.cols = rows, cols
	s.top, s.bottom = 0, rows-1
	s.alloc()
	copy(s.cells, grid[drop:])
	copy(s.wrapped, wrapped[drop:])
	s.known = max(known-drop, 0)
	s.scrolledOff = s.scrolledOff || drop > 0
	s.curRow, s.curCol = cursor-drop, min(s.curCol, cols-1)
	return s.curRow - before
}

// Shift moves the whole grid n rows down (up when negative) to line it up
// with the terminal; rows entering at the top are unknown.
func (s *Screen) Shift(n int) {
	s.epoch++
	old, oldWrapped := s.cells, s.wrapped
	s.alloc()
	for r := range old {
		if to := r + n; to >= 0 && to < s.rows {
			s.cells[to], s.wrapped[to] = old[r], oldWrapped[r]
		}
	}
	s.known = min(max(s.known+n, 0), s.rows)
	s.curRow = clamp(s.curRow+n, 0, s.rows-1)
}

// Repaint returns the bytes that make the terminal show the known rows.
func (s *Screen) Repaint() string {
	var b strings.Builder
	b.WriteString("\x1b[?7l") // a resize mid-paint must not wrap rows
	for r := s.known; r < s.rows; r++ {
		b.WriteString(sprintf("\x1b[%d;1H\x1b[2K%s", r+1, s.RowANSI(r, 0, s.cols)))
	}
	b.WriteString(sprintf("\x1b[?7h\x1b[%d;%dH", s.curRow+1, min(s.curCol, s.cols-1)+1))
	return b.String()
}

func trimBlank(cells []Cell) []Cell {
	n := len(cells)
	for n > 0 && cells[n-1].Ch == 0 {
		n--
	}
	return cells[:n]
}

// Feed processes raw terminal bytes (OSC 6973 already stripped upstream).
func (s *Screen) Feed(b []byte) {
	if len(s.pending) > 0 {
		b = append(s.pending, b...)
		s.pending = nil
	}
	i := 0
	for i < len(b) {
		n, consumed := s.step(b[i:])
		if !consumed {
			s.pending = append([]byte{}, b[i:]...)
			return
		}
		i += n
	}
}

// step consumes one unit from b; returns bytes eaten and whether anything
// was consumed. When a sequence is incomplete it returns consumed=false so
// the tail is held pending until the next feed.
func (s *Screen) step(b []byte) (int, bool) {
	c := b[0]
	switch {
	case c == 0x1b:
		return s.stepEscape(b)
	case c == '\r':
		s.curCol = 0
		return 1, true
	case c == '\n':
		s.lineFeed()
		return 1, true
	case c == '\b':
		if s.curCol > 0 {
			s.curCol--
		}
		return 1, true
	case c == '\t':
		nt := min(8-s.curCol%8, s.cols-1-s.curCol) // tabs stop at the last column
		for range nt {
			s.put(' ')
		}
		return 1, true
	case c == 0x07: // BEL
		return 1, true
	case c < 0x20: // other C0: ignore
		return 1, true
	default:
		r, size := decodeRune(b)
		if r == 0 && size == 0 {
			return 0, false // incomplete utf-8
		}
		s.put(r)
		return size, true
	}
}

// stepEscape handles ESC-prefixed sequences.
func (s *Screen) stepEscape(b []byte) (int, bool) {
	if len(b) < 2 {
		return 0, false
	}
	switch b[1] {
	case '[': // CSI: parameters.. final byte 0x40-0x7e
		for i := 2; i < len(b); i++ {
			if b[i] >= 0x40 && b[i] <= 0x7e {
				s.csi(string(b[2:i]), b[i])
				return i + 1, true
			}
		}
		return 0, false
	case ']': // OSC: consume through BEL or ESC \
		for i := 2; i < len(b); i++ {
			if b[i] == 0x07 {
				return i + 1, true
			}
			if b[i] == 0x1b && i+1 < len(b) && b[i+1] == '\\' {
				return i + 2, true
			}
			if b[i] == 0x1b && i+1 >= len(b) {
				return 0, false
			}
		}
		return 0, false
	case '7': // DECSC
		s.savedRow, s.savedCol = s.curRow, s.curCol
		return 2, true
	case '8': // DECRC
		s.curRow, s.curCol = s.savedRow, s.savedCol
		return 2, true
	case 'M': // RI: reverse linefeed
		if s.curRow == s.top {
			s.scrollDown()
		} else if s.curRow > 0 {
			s.curRow--
		}
		return 2, true
	case '(': // charset designation: consume 1 more
		if len(b) < 3 {
			return 0, false
		}
		return 3, true
	case 'P', 'X', '^', '_': // DCS/SOS/PM/APC: consume through ST
		for i := 2; i+1 < len(b); i++ {
			if b[i] == 0x1b && b[i+1] == '\\' {
				return i + 2, true
			}
		}
		return 0, false
	default:
		return 2, true // two-byte escape: ignore
	}
}

// csi applies one CSI sequence.
func (s *Screen) csi(params string, final byte) {
	private := ""
	if len(params) > 0 && (params[0] == '?' || params[0] == '>' || params[0] == '<') {
		private = string(params[0])
		params = params[1:]
	}
	nums := parseParams(params)

	get := func(i, def int) int {
		if i < len(nums) && nums[i] >= 0 {
			return nums[i]
		}
		return def
	}

	switch final {
	case 'A': // CUU
		s.curRow -= get(0, 1)
		if s.curRow < s.top {
			s.curRow = s.top
		}
	case 'B', 'e': // CUD / VPR
		s.curRow += get(0, 1)
		if s.curRow > s.bottom {
			s.curRow = s.bottom
		}
	case 'C', 'a': // CUF / HPR
		s.curCol += get(0, 1)
		if s.curCol >= s.cols {
			s.curCol = s.cols - 1
		}
	case 'D': // CUB
		s.curCol -= get(0, 1)
		if s.curCol < 0 {
			s.curCol = 0
		}
	case 'E': // CNL
		s.curRow += get(0, 1)
		if s.curRow > s.bottom {
			s.curRow = s.bottom
		}
		s.curCol = 0
	case 'F': // CPL
		s.curRow -= get(0, 1)
		if s.curRow < s.top {
			s.curRow = s.top
		}
		s.curCol = 0
	case 'G', '`': // CHA / HPA
		s.curCol = clamp(get(0, 1)-1, 0, s.cols-1)
	case 'H', 'f': // CUP / HVP
		s.curRow = clampLo(min(get(0, 1)-1, s.rows-1), s.top)
		s.curCol = clampLo(min(get(1, 1)-1, s.cols-1), 0)
	case 'd': // VPA
		s.curRow = clampLo(min(get(0, 1)-1, s.rows-1), s.top)
	case 'J': // ED
		s.eraseDisplay(get(0, 0))
	case 'K': // EL
		s.eraseLine(get(0, 0))
	case 'L': // IL
		s.insertLines(get(0, 1))
	case 'M': // DL
		s.deleteLines(get(0, 1))
	case 'P': // DCH
		s.deleteChars(get(0, 1))
	case '@': // ICH
		s.insertChars(get(0, 1))
	case 'X': // ECH
		n := get(0, 1)
		for i := 0; i < n && s.curCol+i < s.cols; i++ {
			s.cells[s.curRow][s.curCol+i] = Cell{}
		}
	case 'S': // SU
		for range get(0, 1) {
			s.scrollUp()
		}
	case 'T': // SD
		for range get(0, 1) {
			s.scrollDown()
		}
	case 'r': // DECSTBM
		top := get(0, 1) - 1
		bottom := get(1, s.rows) - 1
		if top < 0 {
			top = 0
		}
		if bottom >= s.rows {
			bottom = s.rows - 1
		}
		if top < bottom {
			s.top, s.bottom = top, bottom
			s.curRow, s.curCol = s.top, 0
		}
	case 's': // SCO save
		s.savedRow, s.savedCol = s.curRow, s.curCol
	case 'u': // SCO restore
		s.curRow, s.curCol = s.savedRow, s.savedCol
	case 'h', 'l': // DECSET / DECRST
		if private == "?" {
			for _, n := range nums {
				if n == 1049 || n == 47 || n == 1047 {
					s.setAlt(final == 'h')
				}
			}
		}
	case 'm': // SGR (only what row_ansi needs for repainting)
		s.applySGR(nums)
	}
}

func (s *Screen) setAlt(on bool) {
	s.epoch++
	if on == s.altScreen {
		return
	}
	if on {
		s.savedMain = &Screen{
			rows: s.rows, cols: s.cols, cells: s.cells, wrapped: s.wrapped,
			curRow: s.curRow, curCol: s.curCol, known: s.known,
		}
		s.altScreen = true
		s.alloc()
		s.curRow, s.curCol = 0, 0
	} else {
		s.altScreen = false
		if m := s.savedMain; m != nil {
			s.cells, s.wrapped, s.known = m.cells, m.wrapped, m.known
			s.curRow, s.curCol = m.curRow, m.curCol
			s.savedMain = nil
		}
	}
}

func (s *Screen) applySGR(nums []int) {
	if len(nums) == 0 {
		s.curAttr = Attr{}
		return
	}
	for i := 0; i < len(nums); i++ {
		n := nums[i]
		if n < 0 {
			n = 0
		}
		switch {
		case n == 0:
			s.curAttr = Attr{}
		case n == 1:
			s.curAttr.Bold = true
		case n == 2:
			s.curAttr.Dim = true
		case n == 4:
			s.curAttr.Under = true
		case n == 7:
			s.curAttr.Inverse = true
		case n == 22:
			s.curAttr.Bold, s.curAttr.Dim = false, false
		case n == 24:
			s.curAttr.Under = false
		case n == 27:
			s.curAttr.Inverse = false
		case n >= 30 && n <= 37:
			s.curAttr.Fg = uint32(n - 30)
			s.curAttr.HasFg = true
			s.curAttr.Is24bit = false
		case n == 39:
			s.curAttr.HasFg = false
		case n >= 40 && n <= 47:
			s.curAttr.Bg = uint32(n - 40)
			s.curAttr.HasBg = true
		case n == 49:
			s.curAttr.HasBg = false
		case n >= 90 && n <= 97:
			s.curAttr.Fg = uint32(n - 90 + 8)
			s.curAttr.HasFg = true
		case n >= 100 && n <= 107:
			s.curAttr.Bg = uint32(n - 100 + 8)
			s.curAttr.HasBg = true
		case n == 38 || n == 48:
			// 38;5;n (256) or 38;2;r;g;b (truecolor)
			if i+1 < len(nums) {
				switch nums[i+1] {
				case 5:
					if i+2 < len(nums) {
						v := uint32(nums[i+2])
						if n == 38 {
							s.curAttr.Fg = v
							s.curAttr.HasFg = true
						} else {
							s.curAttr.Bg = v
							s.curAttr.HasBg = true
						}
						i += 2
					}
				case 2:
					if i+4 < len(nums) {
						v := uint32(nums[i+2])<<16 | uint32(nums[i+3])<<8 | uint32(nums[i+4])
						if n == 38 {
							s.curAttr.Fg = v
							s.curAttr.HasFg = true
						} else {
							s.curAttr.Bg = v
							s.curAttr.HasBg = true
						}
						s.curAttr.Is24bit = true
						i += 4
					}
				}
			}
		}
	}
}

// curAttr comment lives on the struct; this var anchor is unused.

func (s *Screen) lineFeed() {
	if s.curRow == s.bottom {
		s.scrollUp()
	} else if s.curRow < s.rows-1 {
		s.curRow++
		s.wrapped[s.curRow-1] = false // a hard LF starts a fresh logical line
	}
}

// put writes one character at the cursor honoring autowrap.
func (s *Screen) put(r rune) {
	w := 1
	if runewidth.RuneWidth(r) == 2 {
		w = 2
	}
	if s.curCol+w > s.cols {
		// autowrap: the logical line continues on the next row
		s.wrapped[s.curRow] = true
		if s.curRow == s.bottom {
			s.scrollUp()
		} else if s.curRow < s.rows-1 {
			s.curRow++
		}
		s.curCol = 0
	}
	s.cells[s.curRow][s.curCol] = Cell{Ch: r, Attr: s.curAttr}
	if w == 2 && s.curCol+1 < s.cols {
		s.cells[s.curRow][s.curCol+1] = Cell{Ch: wideTail}
	}
	s.curCol += w
}

func (s *Screen) eraseDisplay(mode int) {
	s.epoch++
	switch mode {
	case 0: // cursor to end
		s.eraseLine(0)
		for r := s.curRow + 1; r < s.rows; r++ {
			s.clearRow(r)
		}
	case 1: // start to cursor
		for r := 0; r < s.curRow; r++ {
			s.clearRow(r)
		}
		s.eraseLine(1)
	case 2, 3: // whole screen (3: + scrollback)
		for r := range s.rows {
			s.clearRow(r)
		}
		s.known = 0
		if mode == 3 {
			s.scrolledOff = false
		}
	}
}

func (s *Screen) eraseLine(mode int) {
	row := s.cells[s.curRow]
	switch mode {
	case 0: // cursor to end of line
		for c := s.curCol; c < s.cols; c++ {
			row[c] = Cell{}
		}
	case 1: // start of line to cursor
		for c := 0; c <= s.curCol && c < s.cols; c++ {
			row[c] = Cell{}
		}
	case 2:
		for c := range s.cols {
			row[c] = Cell{}
		}
	}
	if mode != 2 {
		s.wrapped[s.curRow] = false
	}
}

func (s *Screen) clearRow(r int) {
	for c := range s.cols {
		s.cells[r][c] = Cell{}
	}
	s.wrapped[r] = false
}

func (s *Screen) scrollUp() {
	s.epoch++
	// shift rows up within the scroll region
	for r := s.top; r < s.bottom; r++ {
		s.cells[r] = s.cells[r+1]
		s.wrapped[r] = s.wrapped[r+1]
	}
	s.cells[s.bottom] = make([]Cell, s.cols)
	s.wrapped[s.bottom] = false
	if s.top == 0 {
		s.scrolledOff = true
		s.known = max(s.known-1, 0)
	}
}

func (s *Screen) scrollDown() {
	s.epoch++
	for r := s.bottom; r > s.top; r-- {
		s.cells[r] = s.cells[r-1]
		s.wrapped[r] = s.wrapped[r-1]
	}
	s.cells[s.top] = make([]Cell, s.cols)
	s.wrapped[s.top] = false
}

func (s *Screen) insertLines(n int) {
	s.epoch++
	if s.curRow < s.top || s.curRow > s.bottom {
		return
	}
	n = min(n, s.bottom-s.curRow+1)
	for r := s.bottom; r >= s.curRow+n; r-- {
		s.cells[r] = s.cells[r-n]
		s.wrapped[r] = s.wrapped[r-n]
	}
	for r := s.curRow; r < s.curRow+n; r++ {
		s.cells[r] = make([]Cell, s.cols)
		s.wrapped[r] = false
	}
}

func (s *Screen) deleteLines(n int) {
	s.epoch++
	if s.curRow < s.top || s.curRow > s.bottom {
		return
	}
	n = min(n, s.bottom-s.curRow+1)
	for r := s.curRow; r <= s.bottom-n; r++ {
		s.cells[r] = s.cells[r+n]
		s.wrapped[r] = s.wrapped[r+n]
	}
	for r := s.bottom - n + 1; r <= s.bottom; r++ {
		s.cells[r] = make([]Cell, s.cols)
		s.wrapped[r] = false
	}
}

func (s *Screen) deleteChars(n int) {
	row := s.cells[s.curRow]
	copy(row[s.curCol:], row[min(s.curCol+n, s.cols):])
	for c := s.cols - n; c < s.cols; c++ {
		if c >= 0 {
			row[c] = Cell{}
		}
	}
	s.wrapped[s.curRow] = false
}

func (s *Screen) insertChars(n int) {
	row := s.cells[s.curRow]
	copy(row[s.curCol+n:], row[s.curCol:])
	for c := s.curCol; c < min(s.curCol+n, s.cols); c++ {
		row[c] = Cell{}
	}
	s.wrapped[s.curRow] = false
}

// RowRange returns the text of row's cells [fromCol, toCol) — built from
// the cell grid, so wide chars occupy exactly their cell count and the
// caller's column arithmetic stays exact.
//
// KEY: slicing a rendered UTF-8 string by cell index is wrong whenever a
// multi-byte char sits before it (the ◆ prompt marker shifted every
// extraction by 2 bytes — the original "no suggestions at wide sizes"
// bug). Walk the cells instead.
func (s *Screen) RowRange(row, fromCol, toCol int) string {
	if row < 0 || row >= s.rows {
		return ""
	}
	fromCol = max(fromCol, 0)
	toCol = min(toCol, s.cols)
	var b strings.Builder
	for c := fromCol; c < toCol; c++ {
		cell := s.cells[row][c]
		if cell.Ch == wideTail {
			continue
		}
		if cell.Ch == 0 {
			// never-written blank: renders as one blank column only when
			// squeezed between written cells.
			if c > fromCol && s.cells[row][c-1].Ch != 0 && c+1 < toCol && s.cells[row][c+1].Ch != 0 {
				b.WriteByte(' ')
			}
			continue
		}
		b.WriteRune(cell.Ch)
	}
	return b.String()
}

// RowText returns row's text up to its last visible cell.
func (s *Screen) RowText(row int) string {
	last := -1
	for c := range s.cols {
		if s.cells[row][c].Ch != 0 {
			last = c
		}
	}
	return s.RowRange(row, 0, last+1)
}

// RowANSI serializes the cells [from, to) of one row with the SGR codes
// needed to repaint them verbatim, starting at column from.
//
// KEY: blanks are erased (ECH) and skipped, never omitted: dropping them
// slides the rest of the row left. ECH also keeps the terminal's own
// soft-wrap flag, which a whole-line erase clears.
func (s *Screen) RowANSI(row, from, to int) string {
	var b strings.Builder
	var last Attr
	blanks := 0
	flush := func() {
		if blanks > 0 {
			b.WriteString(sprintf("\x1b[%dX\x1b[%dC", blanks, blanks))
			blanks = 0
		}
	}
	for _, cell := range s.cells[row][from:min(to, s.cols)] {
		if cell.Ch == wideTail {
			continue
		}
		if cell.Attr != last {
			flush()
			b.WriteString(sgrFor(cell.Attr))
			last = cell.Attr
		}
		if cell.Ch == 0 {
			blanks++
			continue
		}
		flush()
		b.WriteRune(cell.Ch)
	}
	flush()
	if last != (Attr{}) {
		b.WriteString("\x1b[0m")
	}
	return b.String()
}

// WideSpan widens [from, to) so it never cuts a wide char in half.
func (s *Screen) WideSpan(row, from, to int) (int, int) {
	if s.CellAt(row, from).Ch == wideTail {
		from--
	}
	if s.CellAt(row, to).Ch == wideTail {
		to++
	}
	return from, to
}

func sgrFor(a Attr) string {
	parts := []string{"0"} // drop the previous cell's attributes first
	if a.HasFg {
		if a.Is24bit {
			parts = append(parts, sprintf("38;2;%d;%d;%d", a.Fg>>16&0xff, a.Fg>>8&0xff, a.Fg&0xff))
		} else {
			parts = append(parts, sprintf("38;5;%d", a.Fg))
		}
	}
	if a.HasBg {
		if a.Is24bit {
			parts = append(parts, sprintf("48;2;%d;%d;%d", a.Bg>>16&0xff, a.Bg>>8&0xff, a.Bg&0xff))
		} else {
			parts = append(parts, sprintf("48;5;%d", a.Bg))
		}
	}
	if a.Bold {
		parts = append(parts, "1")
	}
	if a.Dim {
		parts = append(parts, "2")
	}
	if a.Under {
		parts = append(parts, "4")
	}
	if a.Inverse {
		parts = append(parts, "7")
	}
	return "\x1b[" + strings.Join(parts, ";") + "m"
}

func parseParams(p string) []int {
	if p == "" {
		return nil
	}
	parts := strings.Split(p, ";")
	out := make([]int, len(parts))
	for i, x := range parts {
		n := 0
		ok := x != ""
		for _, c := range x {
			if c < '0' || c > '9' {
				ok = false
				break
			}
			n = n*10 + int(c-'0')
		}
		if ok {
			out[i] = n
		} else {
			out[i] = -1
		}
	}
	return out
}

func clamp(v, lo, hi int) int {
	if v < lo {
		return lo
	}
	if v > hi {
		return hi
	}
	return v
}

// clampLo clamps only from below (hi may be degenerate during resize races).
func clampLo(v, lo int) int {
	if v < lo {
		return lo
	}
	return v
}

// decodeRune decodes one UTF-8 scalar; (0,0) when incomplete.
func decodeRune(b []byte) (rune, int) {
	c := b[0]
	var size int
	switch {
	case c < 0x80:
		return rune(c), 1
	case c&0xe0 == 0xc0:
		size = 2
	case c&0xf0 == 0xe0:
		size = 3
	case c&0xf8 == 0xf0:
		size = 4
	default:
		return 0xfffd, 1 // stray continuation: replacement
	}
	if len(b) < size {
		return 0, 0
	}
	r := rune(c & (0x7f >> size))
	for i := 1; i < size; i++ {
		if b[i]&0xc0 != 0x80 {
			return 0xfffd, 1
		}
		r = r<<6 | rune(b[i]&0x3f)
	}
	return r, size
}

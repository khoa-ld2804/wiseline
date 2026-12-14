package term

import (
	"bytes"
	"strings"
)

// ANSI constants shared by the tracker and the renderer.
const (
	OSCNumber = "6973"

	CursorHide     = "\x1b[?25l"
	CursorShow     = "\x1b[?25h"
	Reset          = "\x1b[0m"
	GreyFG         = "\x1b[38;5;8m"
	EraseLineRight = "\x1b[K"
	SaveCursor     = "\x1b7"  // DECSC — used for ghost text
	RestoreCursor  = "\x1b8"  // DECRC
	SCOSave        = "\x1b[s" // SCO save — used for popups (upstream parity)
	SCORestore     = "\x1b[u"
)

// Event is one OSC 6973 marker extracted from the PTY stream.
type Event struct {
	Kind byte // 'S' prompt start, 'E' prompt end, 'C' cwd
	CWD  string
}

// Scanner strips OSC 6973 sequences from the PTY byte stream and reports
// them as events at their original byte offsets, so the tracker can apply
// them in order relative to the surrounding screen paint.
//
// KEY: our markers must never reach the real terminal or the vt parser —
// a terminal that does not know OSC 6973 would print it as garbage.
type Scanner struct {
	pending []byte
}

const maxPending = 1 << 16 // an unterminated OSC is dropped after 64 KiB

// ScanOrdered processes one chunk; the cleaned bytes keep the original
// offsets of every event relative to the returned slice.
func (sc *Scanner) ScanOrdered(input []byte) ([]byte, []OffsetEvent) {
	buf := input
	if len(sc.pending) > 0 {
		buf = append(sc.pending, input...)
		sc.pending = nil
	}
	var out []byte
	var events []OffsetEvent
	needle := []byte("\x1b]6973;")
	i := 0
	for i < len(buf) {
		rest := buf[i:]
		at := bytes.Index(rest, needle)
		if at < 0 {
			out = append(out, rest...)
			sc.holdTail(&out, needle)
			break
		}
		out = append(out, rest[:at]...)
		payload := rest[at+len(needle):]
		end, ev, ok := sc.parsePayload(payload)
		if !ok {
			if len(rest) > maxPending {
				// never terminates: forward as plain bytes
				out = append(out, rest[:at+len(needle)]...)
				i += at + len(needle)
				continue
			}
			sc.pending = append([]byte{}, rest...)
			return out, events
		}
		if ev != nil {
			events = append(events, OffsetEvent{Offset: len(out), Event: *ev})
		}
		i += at + len(needle) + end
	}
	return out, events
}

// OffsetEvent is an event anchored at a byte offset of the cleaned stream.
type OffsetEvent struct {
	Offset int
	Event
}

// holdTail stashes a trailing partial-marker suffix into sc.pending,
// removing it from out.
func (sc *Scanner) holdTail(out *[]byte, needle []byte) {
	b := *out
	max := min(len(needle), len(b))
	for keep := max; keep > 0; keep-- {
		if bytes.HasPrefix(needle, b[len(b)-keep:]) {
			sc.pending = append([]byte{}, b[len(b)-keep:]...)
			*out = b[:len(b)-keep]
			return
		}
	}
}

// parsePayload finds the terminator (BEL or ESC \) and decodes the event.
// end is the consumed length including the terminator.
func (sc *Scanner) parsePayload(p []byte) (end int, ev *Event, ok bool) {
	for i := 0; i < len(p); i++ {
		if p[i] == 0x07 {
			return i + 1, decodeEvent(string(p[:i])), true
		}
		if p[i] == 0x1b {
			if i+1 < len(p) && p[i+1] == '\\' {
				return i + 2, decodeEvent(string(p[:i])), true
			}
			return 0, nil, false // ESC that is not ST: unterminated
		}
	}
	return 0, nil, false
}

func decodeEvent(payload string) *Event {
	switch {
	case payload == "PS":
		return &Event{Kind: 'S'}
	case payload == "PE":
		return &Event{Kind: 'E'}
	case strings.HasPrefix(payload, "CWD;"):
		return &Event{Kind: 'C', CWD: unescapeOSC(payload[4:])}
	case strings.HasPrefix(payload, "CWDRAW;"):
		return &Event{Kind: 'C', CWD: payload[7:]}
	default:
		return nil
	}
}

func unescapeOSC(s string) string {
	r := strings.NewReplacer("\\\\", "\\\\", "\\x3b", ";", "\\x1b", "\x1b", "\\x07", "\x07", "\\x0a", "\n")
	return r.Replace(s)
}

// Printable replaces every control character with '?' (one cell wide) so a
// malicious generator can never smuggle escape sequences into the UI.
func Printable(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r < 0x20 || r == 0x7f || (r >= 0x80 && r < 0xa0) {
			b.WriteByte('?')
			continue
		}
		b.WriteRune(r)
	}
	return b.String()
}

package term

import (
	"os"
	"strings"
	"testing"
)

// TestReplayDump feeds the exact byte stream captured from a real bash
// startup (WIS_DUMP_BYTES hex dump, one read-chunk per line).
func TestReplayDump(t *testing.T) {
	path := os.Getenv("WIS_DUMP_REPLAY")
	if path == "" {
		t.Skip("set WIS_DUMP_REPLAY=<hex dump file>")
	}
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	tr := NewTracker(24, 80)
	sc := Scanner{}
	for _, line := range strings.Split(string(data), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 0 {
			continue
		}
		chunk := make([]byte, 0, len(fields))
		for _, f := range fields {
			var b byte
			for _, c := range f {
				b = b<<4 | hexVal(byte(c))
			}
			chunk = append(chunk, b)
		}
		clean, events := sc.ScanOrdered(chunk)
		t.Logf("chunk %q -> %d clean bytes, %d events", line[:min(len(line), 40)], len(clean), len(events))
		tr.FeedOrdered(clean, events)
	}
	st := tr.State()
	t.Logf("command=%q row=%d col=%d", st.Command, st.CursorRow, st.CursorCol)
}

func hexVal(c byte) byte {
	switch {
	case c >= '0' && c <= '9':
		return c - '0'
	case c >= 'a' && c <= 'f':
		return c - 'a' + 10
	case c >= 'A' && c <= 'F':
		return c - 'A' + 10
	}
	return 0
}

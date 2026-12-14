// Package history parses shell history files and ranks past commands by
// usage, so the tools you actually run float to the top of completion.
package history

import (
	"bufio"
	"math"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

// Shell identifies the wrapped shell.
type Shell string

const (
	Bash       Shell = "bash"
	Zsh        Shell = "zsh"
	Fish       Shell = "fish"
	Pwsh       Shell = "pwsh"
	Powershell Shell = "powershell"
	Xonsh      Shell = "xonsh"
	Nu         Shell = "nu"
	Cmd        Shell = "cmd"
)

// maxEntries caps the in-memory snapshot (newest kept).
const maxEntries = 10000

// maxFileBytes caps one history file read; an oversized file keeps its
// newest tail.
const maxFileBytes = 16 << 20

// halfLifeDays: usage score halves every 14 days since last use.
const halfLifeDays = 14.0

type usageRecord struct {
	count int
	last  time.Time
}

// Store is the shell-history snapshot plus the wiseline usage log.
//
// KEY: upstream inshellisense ranks history purely by recency (newest
// first). OUR addition is the usage log: every executed command is appended
// to ~/.local/share/wiseline/usage.jsonl and scores candidates by
// count × 2^(-daysSinceLastUse/14) — frequent + recent beats merely recent.
type Store struct {
	mu      sync.RWMutex
	shell   Shell
	entries []string // newest first, deduped
	usage   map[string]*usageRecord
	usageBy map[string]map[string]int // dir -> command -> count
	logPath string
}

// NewStore loads history + usage for a shell. logPath empty = read-only.
func NewStore(shell Shell, logPath string) *Store {
	s := &Store{shell: shell, logPath: logPath, usage: map[string]*usageRecord{}, usageBy: map[string]map[string]int{}}
	s.entries = loadFor(shell)
	s.loadUsage()
	return s
}

// Entries returns the newest-first snapshot.
func (s *Store) Entries() []string {
	s.mu.RLock()
	defer s.mu.RUnlock()
	return s.entries
}

// Revision is the max mtime over candidate history files (0 if none).
func (s *Store) Revision() int64 {
	var max int64
	for _, p := range candidates(s.shell) {
		if st, err := os.Stat(p); err == nil {
			m := st.ModTime().UnixMilli()
			if m > max {
				max = m
			}
		}
	}
	return max
}

// RefreshReload reloads the history snapshot if its revision moved.
func (s *Store) RefreshReload(last int64) int64 {
	rev := s.Revision()
	if rev != 0 && rev != last {
		s.mu.Lock()
		s.entries = loadFor(s.shell)
		s.mu.Unlock()
	}
	return rev
}

// BestTail returns the tail of the highest-scored history entry that
// starts with line and is longer than it.
func (s *Store) BestTail(line string) (string, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	best := ""
	bestScore := -1.0
	for _, h := range s.entries {
		if len(h) > len(line) && strings.HasPrefix(h, line) {
			score := s.score(h)
			if score > bestScore {
				bestScore = score
				best = h[len(line):]
			}
		}
	}
	return best, best != ""
}

// UsageBoost maps a first-word command name to a boosted popup priority.
// Frequent + recent commands outrank the default 40.
func (s *Store) UsageBoost(name string) (uint8, bool) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	u, ok := s.usage[name]
	if !ok || u.count == 0 {
		return 0, false
	}
	score := s.score(name)
	if score < 0.5 {
		return 0, false
	}
	boost := uint8(math.Min(100, 41+score*4))
	return boost, true
}

func (s *Store) score(cmd string) float64 {
	u := s.usage[cmd]
	if u == nil {
		// never logged: positional recency, tiny positive so newest wins
		return 0.1
	}
	days := time.Since(u.last).Hours() / 24
	return float64(u.count) * math.Pow(0.5, days/halfLifeDays)
}

// RecordExecution appends one usage record. Called when the session detects
// a submitted command line.
func (s *Store) RecordExecution(line, dir string) {
	cmd := strings.TrimSpace(line)
	if cmd == "" {
		return
	}
	first := cmd
	if i := strings.IndexAny(cmd, " \t"); i >= 0 {
		first = cmd[:i]
	}
	s.mu.Lock()
	u := s.usage[first]
	if u == nil {
		u = &usageRecord{}
		s.usage[first] = u
	}
	u.count++
	u.last = time.Now()
	if s.usageBy[dir] == nil {
		s.usageBy[dir] = map[string]int{}
	}
	s.usageBy[dir][first]++
	s.mu.Unlock()

	if s.logPath == "" {
		return
	}
	_ = os.MkdirAll(filepath.Dir(s.logPath), 0o755)
	f, err := os.OpenFile(s.logPath, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return
	}
	defer f.Close()
	ts := time.Now().UnixMilli()
	escaped := strings.NewReplacer("\\", "\\\\", "\n", "\\n", ";", "\\;").Replace(cmd)
	_, _ = f.WriteString(escaped + "\x1f" + dir + "\x1f" + itoa(ts) + "\n")
}

func itoa(n int64) string {
	if n == 0 {
		return "0"
	}
	neg := n < 0
	if neg {
		n = -n
	}
	var b [20]byte
	i := len(b)
	for n > 0 {
		i--
		b[i] = byte('0' + n%10)
		n /= 10
	}
	if neg {
		i--
		b[i] = '-'
	}
	return string(b[i:])
}

func (s *Store) loadUsage() {
	if s.logPath == "" {
		return
	}
	f, err := os.Open(s.logPath)
	if err != nil {
		return
	}
	defer f.Close()
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 1<<20)
	for sc.Scan() {
		parts := strings.Split(sc.Text(), "\x1f")
		if len(parts) != 3 {
			continue
		}
		cmd := strings.NewReplacer("\\\\", "\\", "\\n", "\n", "\\;", ";").Replace(parts[0])
		dir := parts[1]
		var ts int64
		for _, c := range parts[2] {
			if c < '0' || c > '9' {
				ts = 0
				break
			}
			ts = ts*10 + int64(c-'0')
		}
		first := cmd
		if i := strings.IndexAny(cmd, " \t"); i >= 0 {
			first = cmd[:i]
		}
		u := s.usage[first]
		if u == nil {
			u = &usageRecord{}
			s.usage[first] = u
		}
		u.count++
		if t := time.UnixMilli(ts); t.After(u.last) {
			u.last = t
		}
		if s.usageBy[dir] == nil {
			s.usageBy[dir] = map[string]int{}
		}
		s.usageBy[dir][first]++
	}
}

// ---- shell history file parsing ----

// candidates lists history file paths for a shell, $HISTFILE first.
func candidates(shell Shell) []string {
	var out []string
	if hf := os.Getenv("HISTFILE"); hf != "" {
		out = append(out, hf)
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return out
	}
	switch shell {
	case Zsh:
		out = append(out, filepath.Join(home, ".zsh_history"))
	case Pwsh, Powershell:
		// PSReadLine writes plain-line history here (both pwsh 7 and
		// Windows PowerShell 5.1); parseBash handles the format.
		if cfg, err := os.UserConfigDir(); err == nil {
			out = append(out, filepath.Join(cfg,
				"Microsoft", "Windows", "PowerShell", "PSReadLine", "ConsoleHost_history.txt"))
		}
	case Fish:
		if xdg := os.Getenv("XDG_DATA_HOME"); xdg != "" {
			out = append(out, filepath.Join(xdg, "fish", "fish_history"))
		}
		out = append(out,
			filepath.Join(home, ".local", "share", "fish", "fish_history"),
			filepath.Join(home, ".config", "fish", "fish_history"))
	case Cmd:
		// cmd.exe keeps no persistent history file (doskey macros only);
		// HISTFILE above stays the single candidate.
	default: // bash and everything posix-ish
		out = append(out, filepath.Join(home, ".bash_history"))
	}
	return out
}

func loadFor(shell Shell) []string {
	var entries []string
	seen := map[string]bool{}
	for _, p := range candidates(shell) {
		for _, e := range parseFile(p, shell) {
			if !seen[e] {
				seen[e] = true
				entries = append([]string{e}, entries...) // newest first
				if len(entries) >= maxEntries {
					return entries
				}
			}
		}
	}
	return entries
}

func parseFile(path string, shell Shell) []string {
	st, err := os.Stat(path)
	if err != nil || !st.Mode().IsRegular() {
		return nil
	}
	f, err := os.Open(path)
	if err != nil {
		return nil
	}
	defer f.Close()

	var lines []string
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 64*1024), 256*1024)
	for sc.Scan() {
		lines = append(lines, sc.Text())
	}
	switch shell {
	case Zsh:
		return parseZsh(lines)
	case Fish:
		return parseFish(lines)
	default:
		return parsePosix(lines)
	}
}

// parsePosix: one command per line; an odd trailing backslash run continues
// to the next line (joined with a space); `#`-prefixed HISTTIMEFORMAT
// stamps are skipped.
func parsePosix(lines []string) []string {
	var out []string
	var carry string
	for _, l := range lines {
		if carry != "" {
			l = carry + " " + l
			carry = ""
		}
		if strings.HasPrefix(l, "#") {
			continue
		}
		if backslashRun(l)%2 == 1 {
			carry = strings.TrimSuffix(l, "\\")
			continue
		}
		if l != "" {
			out = append(out, l)
		}
	}
	if carry != "" {
		out = append(out, carry)
	}
	return out
}

func backslashRun(s string) int {
	n := 0
	for i := len(s) - 1; i >= 0 && s[i] == '\\'; i-- {
		n++
	}
	return n
}

// parseZsh: extended format `: <start>:<elapsed>;<cmd>` (plain lines pass
// through) after unmetafy — zsh stores 0x83 as Meta + byte^0x20.
func parseZsh(lines []string) []string {
	out := make([]string, 0, len(lines))
	for _, l := range lines {
		l = unmetafy(l)
		if strings.HasPrefix(l, ":") {
			if i := strings.Index(l, ";"); i >= 0 {
				l = l[i+1:]
			}
		}
		if l != "" {
			out = append(out, l)
		}
	}
	return out
}

func unmetafy(s string) string {
	if !strings.ContainsRune(s, '\x83') {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == 0x83 && i+1 < len(s) {
			i++
			b.WriteByte(s[i] ^ 0x20)
		} else {
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

// parseFish: YAML-ish `- cmd: <text>` records; literal "\n" joins lines.
func parseFish(lines []string) []string {
	var out []string
	for _, l := range lines {
		if strings.HasPrefix(l, "- cmd: ") {
			cmd := strings.TrimPrefix(l, "- cmd: ")
			cmd = strings.ReplaceAll(cmd, "\\n", " ")
			if cmd != "" {
				out = append(out, cmd)
			}
		}
	}
	return out
}

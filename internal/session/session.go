// Package session runs the wrapped shell: a PTY proxy that intercepts
// keystrokes, tracks the command line, and draws ghost text + popups over
// the passthrough stream.
package session

import (
	"bytes"
	"context"
	"embed"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"runtime/debug"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/mattn/go-runewidth"
	xterm "golang.org/x/term"

	"github.com/khoa-ld2804/wiseline/internal/config"
	"github.com/khoa-ld2804/wiseline/internal/history"
	"github.com/khoa-ld2804/wiseline/internal/render"
	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/suggest"
	"github.com/khoa-ld2804/wiseline/internal/term"
)

//go:embed scripts/shellIntegration.bash scripts/shellIntegration.zsh scripts/shellIntegration.fish scripts/shellIntegration.ps1
var scriptsFS embed.FS

// UI state machine for the popup.
type popupMode int

const (
	popupHidden popupMode = iota
	popupDismissed
	popupVisible
)

// Session wires the pieces for one wrapped shell run.
type Session struct {
	cfg      *config.Config
	shell    history.Shell
	tracker  *term.Tracker
	scanner  term.Scanner
	renderer *render.Renderer
	engine   *suggest.Engine
	usage    *history.Store

	pty      io.ReadWriteCloser
	child    *exec.Cmd
	stdout   *os.File
	oldState *xterm.State

	// suggestion plumbing
	reqMu       sync.Mutex
	reqSeq      int64
	pending     string // typed text the latest in-flight request was for
	resCh       chan suggestResponse
	engineReady chan *suggest.Engine
	ranked      []spec.Suggestion
	activeIdx   int
	ghostTail   string
	argHint     *string
	histRev     int64

	popup         popupMode
	navigated     bool // the user moved into the popup list with next_suggestion
	noPopup       bool // until the next key: a recalled line or a resize
	submitting    bool
	awaitEcho     bool
	justRequested bool // a completion request started this loop pass
	echoModel     *editState
	lastTyped     string
	haveResultFor string

	preForwardCommand string
	forwardedAt       time.Time
	stdinDead         bool
	debugOnce         sync.Once
	debugFile         *os.File

	// resize recovery
	needSync      bool // ask the terminal for its cursor row at the next prompt
	needRepaint   bool // leftovers of a popup that was open during the resize
	cursorQueries int  // unanswered cursor reports
	queryRow      int  // the model's cursor row at the latest query

	outBuf bytes.Buffer
}

type editState struct {
	command string
	offset  int
}

// Run executes one wrapped session; it returns the child's exit code.
//
// KEY: the shell spawns FIRST and the engine (spec index + history +
// usage log, ~7-10 ms) builds in the background — time-to-prompt never
// waits on completion data. Until the engine publishes, keystrokes pass
// through and maybeRequest simply does nothing.
func Run(cfg *config.Config, shell history.Shell) int {
	// KEY: a session idles for hours on a small heap: collect at +50%
	// instead of Go's +100% (measured 8.7 -> 7.0 MB private after use, same
	// keystroke latency). A GOGC the user set wins.
	if os.Getenv("GOGC") == "" {
		debug.SetGCPercent(50)
	}
	s := &Session{
		cfg:         cfg,
		shell:       shell,
		engineReady: make(chan *suggest.Engine, 1),
	}
	return s.run()
}

func buildEngine(shell history.Shell) *suggest.Engine {
	reg, err := spec.NewWiscRegistry()
	if err != nil {
		fmt.Fprintf(os.Stderr, "wis: spec corpus failed: %v\n", err)
	}
	usage := history.NewStore(shell, usageLogPath())
	// Warm the two most common specs so the first keystroke is free.
	_ = reg.GetSpec("git")
	_ = reg.GetSpec("ls")
	return &suggest.Engine{
		Registry: reg,
		History:  usage,
		Shell:    shell,
	}
}

func usageLogPath() string {
	if home, err := os.UserHomeDir(); err == nil {
		return filepath.Join(home, ".local", "share", "wiseline", "usage.jsonl")
	}
	return ""
}

// scriptsDir unpacks the embedded integration scripts.
func scriptsDir() string {
	dir, err := os.UserCacheDir()
	if err != nil {
		dir = os.TempDir()
	}
	root := filepath.Join(dir, "wiseline")
	for _, name := range []string{"shellIntegration.bash", "shellIntegration.zsh", "shellIntegration.fish", "shellIntegration.ps1"} {
		data, err := scriptsFS.ReadFile("scripts/" + name)
		if err != nil {
			continue
		}
		_ = os.MkdirAll(root, 0o755)
		_ = os.WriteFile(filepath.Join(root, name), data, 0o644)
	}
	return root
}

// termSize reads the terminal size from stdout first: Windows can only
// query the screen buffer through an output handle. Falls back to stdin.
func termSize() (width, height int, err error) {
	if width, height, err = xterm.GetSize(int(os.Stdout.Fd())); err == nil {
		return width, height, nil
	}
	return xterm.GetSize(int(os.Stdin.Fd()))
}

// spawnChild starts the shell under a PTY with the integration applied.
func (s *Session) spawnChild(rows, cols int) error {
	scripts := scriptsDir()
	var bin string
	var err error
	if s.shell == history.Cmd {
		// ComSpec is the canonical cmd.exe location; LookPath covers a
		// stripped or reordered PATH.
		if cs := os.Getenv("ComSpec"); cs != "" {
			bin = cs
		} else {
			bin, err = exec.LookPath("cmd")
		}
	} else {
		bin, err = exec.LookPath(string(s.shell))
	}
	if err == nil && runtime.GOOS == "windows" && s.shell == history.Bash && isWSLLauncher(bin) {
		// System32\bash.exe and the WindowsApps alias start WSL, not Git
		// Bash; fall through to the Git candidates below.
		err = exec.ErrNotFound
	}
	if err != nil && runtime.GOOS == "windows" {
		// Git Bash and PowerShell often live off-PATH; try the usual
		// suspects before giving up.
		switch s.shell {
		case history.Bash:
			for _, p := range []string{
				`C:\Program Files\Git\bin\bash.exe`,
				`C:\Program Files (x86)\Git\bin\bash.exe`,
			} {
				if _, statErr := os.Stat(p); statErr == nil {
					bin, err = p, nil
					break
				}
			}
		case history.Pwsh:
			bin, err = exec.LookPath("powershell")
		}
	}
	if err != nil {
		return fmt.Errorf("shell not found: %s", s.shell)
	}

	var argv []string
	switch s.shell {
	case history.Bash:
		// ToSlash: Git Bash (msys) handles C:/ style paths, not C:\ style.
		argv = []string{bin, "--init-file", filepath.ToSlash(filepath.Join(scripts, "shellIntegration.bash"))}
	case history.Zsh:
		argv = []string{bin}
	case history.Fish:
		argv = []string{bin, "--init-command", fmt.Sprintf("source '%s'", filepath.Join(scripts, "shellIntegration.fish"))}
	case history.Pwsh:
		argv = []string{bin, "-NoLogo", "-NoExit", "-ExecutionPolicy", "Bypass",
			"-Command", fmt.Sprintf(". '%s'", filepath.ToSlash(filepath.Join(scripts, "shellIntegration.ps1")))}
	case history.Cmd:
		// cmd takes no session flags; the prompt markers ride in through
		// PROMPT (see cmdPrompt below).
		argv = []string{bin}
	default:
		argv = []string{bin, "--interactive"}
	}

	cmd := exec.Command(argv[0], argv[1:]...)
	cmd.Args = argv
	env := os.Environ()
	if runtime.GOOS == "windows" {
		// Git Bash hands wis its PWD rewritten as C:/...; bash would keep that
		// spelling (no ~ in \w). Let the shell work its directory out.
		env = slices.DeleteFunc(env, func(e string) bool {
			k, _, _ := strings.Cut(e, "=")
			return strings.EqualFold(k, "PWD") || strings.EqualFold(k, "OLDPWD")
		})
	}
	cmd.Env = append(env,
		"WISTERM=1",
		"WISELINE=1",
		"WIS_BASH_INIT_FILE=1",
		"WIS_WRAPPED=1", // rc hooks skip: no wis inside wis (Zig sets it too)
		"TERM=xterm-256color",
	)
	if s.shell == history.Cmd {
		// cmd.exe cannot source an init script and cannot escape `$P`
		// inside its own prompt, so the OSC-6973 markers ride in through
		// PROMPT. A user-set PROMPT is WRAPPED, not replaced: their prompt
		// renders verbatim between the markers. The inherited entry is
		// stripped first — a duplicate key in a CreateProcess block is
		// ambiguous.
		cmd.Env = append(stripEnvKey(cmd.Env, "PROMPT"), "PROMPT="+cmdPrompt(os.Getenv("PROMPT")))
	}
	if s.shell == history.Zsh {
		home, _ := os.UserHomeDir()
		userZdot := os.Getenv("ZDOTDIR")
		if userZdot == "" {
			userZdot = home
		}
		dotdir := filepath.Join(scripts, "zsh-dotdir")
		_ = os.MkdirAll(dotdir, 0o755)
		integration := filepath.Join(scripts, "shellIntegration.zsh")
		rc := fmt.Sprintf(`[[ -n "${USER_ZDOTDIR:-}" && -f "$USER_ZDOTDIR/.zshrc" ]] && source "$USER_ZDOTDIR/.zshrc"
[[ -f %q ]] && source %q
`, integration, integration)
		_ = os.WriteFile(filepath.Join(dotdir, ".zshrc"), []byte(rc), 0o644)
		cmd.Env = append(cmd.Env, "USER_ZDOTDIR="+userZdot, "ZDOTDIR="+dotdir)
	}

	f, err := startPTY(cmd, rows, cols)
	if err != nil {
		return err
	}
	s.pty = f
	s.child = cmd
	return nil
}

// isWSLLauncher reports whether a bash.exe path is the WSL launcher.
func isWSLLauncher(path string) bool {
	p := strings.ToLower(path)
	return strings.Contains(p, `\windows\system32\`) || strings.Contains(p, `\windowsapps\`)
}

// cmdPrompt composes cmd.exe's PROMPT carrying the OSC-6973 markers the
// tracker needs: prompt start, CWDRAW (cmd's $P prints the path itself),
// the user's prompt (default `$P$G `), prompt end. cmd's PROMPT syntax:
// `$E` = ESC, `$P` = path, `$G` = `>`. OSC sequences are terminated with
// ST (`$E\`) — cmd has no BEL escape, and the scanner accepts both.
func cmdPrompt(user string) string {
	if user == "" {
		user = "$P$G "
	}
	return "$E]6973;PS$E\\" + "$E]6973;CWDRAW;$P$E\\" + user + "$E]6973;PE$E\\"
}

// stripEnvKey removes KEY=... entries (case-insensitive) so an appended
// replacement wins; a CreateProcess block with duplicate keys is
// resolved inconsistently by the child.
func stripEnvKey(env []string, key string) []string {
	out := make([]string, 0, len(env)+1)
	for _, e := range env {
		if len(e) > len(key) && strings.EqualFold(e[:len(key)], key) && e[len(key)] == '=' {
			continue
		}
		out = append(out, e)
	}
	return out
}

func (s *Session) run() int {
	fd := int(os.Stdin.Fd())
	ws, err := xterm.GetState(fd)
	if err != nil {
		fmt.Fprintln(os.Stderr, "wis: start from an interactive terminal")
		return 1
	}
	restoreConsole := prepareConsole()
	defer restoreConsole()
	width, height, err := termSize()
	if err != nil || width <= 0 || height <= 0 {
		width, height = 80, 24
	}
	s.oldState = ws
	s.stdout = os.Stdout
	s.tracker = term.NewTracker(height, width)
	if os.Getenv("WIS_DEBUG") != "" {
		term.DebugHook = func(format string, args ...any) { s.debug("tracker: "+format, args...) }
	}
	s.renderer = render.NewRenderer(render.Config{
		Mode:             s.cfg.UIMode(),
		MaxSuggestions:   s.cfg.MaxSuggestions,
		UseNerdFont:      s.cfg.UseNerdFont,
		BoxBorderStyle:   s.cfg.BoxBorderStyle,
		ActiveBackground: s.cfg.ActiveBackground,
	})
	s.resCh = make(chan suggestResponse, 8)

	if err := s.spawnChild(height, width); err != nil {
		fmt.Fprintf(os.Stderr, "wis: %v\n", err)
		return 1
	}

	// KEY: completion data (spec index + history + usage log) builds in the
	// background — the shell is already up and the prompt is visible while
	// this runs. The engineReady case below publishes it into the loop.
	go func() { s.engineReady <- buildEngine(s.shell) }()

	raw, err := xterm.MakeRaw(fd)
	if err == nil {
		s.oldState = raw
	}
	defer func() { _ = xterm.Restore(fd, s.oldState) }()

	// Blank screen + home so the model (empty at 0,0) matches the terminal
	// and cursor-relative draws stay honest. No ESC[3J: scrollback is the
	// user's, and most terminals keep the cleared screen in it.
	s.writeNow("\x1b[2J\x1b[H")

	// resize passthrough (SIGWINCH on POSIX, console poll on Windows)
	winch, stopResize := resizeSignal()
	defer stopResize()

	exitCh := make(chan int, 1)
	go func() {
		_ = s.child.Wait()
		exitCh <- exitCodeOf(s.child)
	}()

	ptys := make(chan []byte, 64)
	go func() {
		buf := make([]byte, 4096)
		for {
			n, err := s.pty.Read(buf)
			if n > 0 {
				chunk := make([]byte, n)
				copy(chunk, buf[:n])
				ptys <- chunk
			}
			if err != nil {
				close(ptys)
				return
			}
		}
	}()

	keys := make(chan []byte, 64)
	go func() {
		buf := make([]byte, 1024)
		for {
			n, err := os.Stdin.Read(buf)
			if n > 0 {
				chunk := make([]byte, n)
				copy(chunk, buf[:n])
				keys <- chunk
			}
			if err != nil {
				close(keys)
				return
			}
		}
	}()

	resCh := s.resCh

	exit := -1
	for {
		select {
		case code := <-exitCh:
			exit = code
			// drain the exited pty briefly
			s.drain()
		case <-winch:
			if w, h, err := termSize(); err == nil && w > 0 && h > 0 {
				_ = resizePTY(s.pty, h, w)
				s.resize(h, w)
			}
		case chunk, ok := <-ptys:
			if !ok {
				// child output closed forever: a closed channel is always
				// ready and would spin the loop — disable the case.
				ptys = nil
				continue
			}
			if len(chunk) > 0 {
				s.handlePTY(chunk)
			}
		case kb, ok := <-keys:
			if !ok {
				if !s.stdinDead {
					s.stdinDead = true
				}
				keys = nil // same anti-spin rule as ptys
				continue
			}
			if len(kb) > 0 {
				s.handleKeys(kb)
			}
		case res := <-resCh:
			s.applyResponse(res)
		case eng := <-s.engineReady:
			// Engine published from the background builder; from here on
			// completion is available.
			s.engine = eng
			s.usage = eng.History
			s.histRev = s.usage.Revision()
		}
		// suggestion work first so its UI bytes flush in the same write.
		s.maybeRequest()
		if s.justRequested {
			s.justRequested = false
			s.awaitFreshResult(resCh)
		}
		s.syncCursor()
		s.writeBuf()
		if exit >= 0 {
			// Erase our popup/ghost, then a soft reset (DECSTR: colours,
			// cursor visibility, key modes, margins). Not RIS: that also
			// wipes the screen and scrollback.
			s.renderer.Clear(&s.outBuf)
			s.writeBuf()
			s.writeNow("\x1b[!p")
			return exit
		}
	}
}

// resize follows a terminal size change.
//
// KEY: the terminal reflowed its content before we hear about it, so a
// popup that was open may have wrapped and its rows moved: it can't be
// erased in place, the screen is repainted from the model instead.
func (s *Session) resize(rows, cols int) {
	// The model knows every visible row unless scrollback rows come back in;
	// narrowing only pushes rows out.
	scr := s.tracker.Screen()
	allKnown := !scr.ScrolledOff() || (cols < scr.Cols() && rows <= scr.Rows())
	s.renderer.ClearGhost(&s.outBuf)
	s.needRepaint = s.needRepaint || s.renderer.PopupVisible()
	s.renderer.ForgetPopup()
	s.popup = popupHidden
	s.noPopup = true // no flicker while the window is being dragged
	s.tracker.Resize(rows, cols)
	if allKnown && s.needRepaint {
		s.outBuf.WriteString(s.tracker.Screen().Repaint())
	}
	s.needSync = true // always: a new query voids the replies still under way
}

// syncCursor asks the terminal where its cursor really is. Terminals differ
// in what a resize scrolls, and a wrong row makes the popup cover the
// wrong lines. Only at a prompt: a running program may own the replies.
func (s *Session) syncCursor() {
	if !s.needSync || s.tracker.TerminalAppActive() || !s.tracker.HasPromptAnchor() {
		return
	}
	s.needSync = false
	s.cursorQueries++
	s.queryRow = s.tracker.State().CursorRow
	s.outBuf.WriteString("\x1b[6n")
}

var cursorReport = regexp.MustCompile("\x1b\\[(\\d+);\\d+R")

// takeCursorReport consumes the reply to syncCursor from the key stream.
func (s *Session) takeCursorReport(kb []byte) []byte {
	if s.cursorQueries == 0 {
		return kb
	}
	m := cursorReport.FindSubmatchIndex(kb)
	if m == nil {
		return kb
	}
	s.cursorQueries--
	if s.cursorQueries == 0 { // older replies describe an older size
		row, _ := strconv.Atoi(string(kb[m[2]:m[3]]))
		s.tracker.SyncRow(row - 1 - s.queryRow)
		if s.needRepaint {
			s.outBuf.WriteString(s.tracker.Screen().Repaint())
		}
	}
	return append(kb[:m[0]:m[0]], kb[m[1]:]...)
}

func (s *Session) writeBuf() {
	if s.outBuf.Len() > 0 {
		// KEY: synchronized output (DEC 2026): the terminal shows the whole
		// batch (echo + popup erase/redraw) at once, never a half-drawn box.
		// Terminals without it ignore the mode. Full-screen apps get their
		// bytes untouched.
		if !s.tracker.TerminalAppActive() {
			_, _ = s.stdout.WriteString(syncStart + s.outBuf.String() + syncEnd)
			s.outBuf.Reset()
			return
		}
		_, _ = s.stdout.WriteString(s.outBuf.String())
		// KEY: truncate after writing — a flush that leaves the bytes in
		// the buffer makes the next writeBuf re-emit them (doubled output).
		s.outBuf.Reset()
	}
}

func (s *Session) writeNow(b string) {
	_, _ = s.stdout.WriteString(b)
}

// syncStart/syncEnd bracket one frame (DEC private mode 2026).
const syncStart, syncEnd = "\x1b[?2026h", "\x1b[?2026l"

// win32InputMode is DECSET/DECRST 9001 (win32-input-mode).
var win32InputMode = [][]byte{[]byte("\x1b[?9001h"), []byte("\x1b[?9001l")}

// stripWin32InputMode drops win32-input-mode requests from shell output.
//
// KEY (Windows): the ConPTY hosting the shell requests win32-input-mode at
// startup. Forwarded to the user's console, that request switches the
// console to reporting every key as `ESC [ Vk;Sc;Uc;Kd;Cs;Rc _`, so Tab
// reaches wis as `ESC[9;15;9;1;0;1_` instead of `\t` and the
// accept/next/previous bindings never match. ConPTY accepts plain VT input
// just as well, so the request is not forwarded. A sequence split across
// two reads would slip through; ConPTY emits it once, at startup.
func stripWin32InputMode(b []byte) []byte {
	for _, seq := range win32InputMode {
		if bytes.Contains(b, seq) {
			b = bytes.ReplaceAll(b, seq, nil)
		}
	}
	return b
}

// handlePTY processes one output chunk from the wrapped shell.
func (s *Session) handlePTY(chunk []byte) {
	if path := os.Getenv("WIS_DUMP_BYTES"); path != "" {
		if f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644); err == nil {
			for _, b := range chunk {
				fmt.Fprintf(f, "%02x ", b)
			}
			fmt.Fprintln(f)
			f.Close()
		}
	}
	chunk = stripWin32InputMode(chunk)
	clean, events := s.scanner.ScanOrdered(chunk)
	s.tracker.FeedOrdered(clean, events)
	if len(clean) > 0 {
		// erase-then-forward: our UI must never sit on top of new output.
		// KEY: the model has already taken this chunk, so it can tell when
		// the output left the popup's rows alone (the echo of a typed key):
		// then the popup stays up and the next result redraws it in place,
		// instead of a blank frame on every keystroke.
		if s.renderer.PopupIntact(s.tracker) {
			s.renderer.ClearGhost(&s.outBuf)
		} else {
			s.renderer.Clear(&s.outBuf)
		}
		s.outBuf.WriteString(string(clean))
	}

	promptStart := false
	promptEnd := false
	for _, ev := range events {
		switch ev.Kind {
		case 'S':
			promptStart = true
		case 'E':
			promptEnd = true
		case 'C':
			// nothing extra: tracker records cwd
		}
	}
	if promptStart {
		// A new prompt: reset per-command UI state.
		s.popup = popupHidden
		s.submitting = false
		s.awaitEcho = false
		s.echoModel = nil
		s.ranked = nil
		s.ghostTail = ""
		s.argHint = nil
		if s.usage != nil { // the first prompt can beat the engine build
			s.histRev = s.usage.RefreshReload(s.histRev)
		}
		s.lastTyped = ""
		s.haveResultFor = ""
	}
	_ = promptEnd
}

// handleKeys processes one stdin chunk.
func (s *Session) handleKeys(kb []byte) {
	if kb = s.takeCursorReport(kb); len(kb) == 0 {
		return
	}
	if s.tracker.TerminalAppActive() {
		// Full-screen app owns the terminal: raw passthrough.
		s.write(s.pty, kb)
		return
	}
	if s.tracker.WantsFallbackAnchor() {
		s.tracker.SetFallbackAnchor()
	}
	for _, unit := range splitKeys(kb) {
		s.handleKey(unit)
	}
}

func (s *Session) handleKey(kb []byte) {
	if s.tracker.State().Command == "" && s.submitting {
		s.submitting = false
	}

	// KEY: focus reports (ConPTY turns on ?1004 at start) are not keys:
	// pass them to the shell untouched, or a click outside the window
	// would hide the popup and send the next Tab to the shell.
	if bytes.Equal(kb, []byte("\x1b[I")) || bytes.Equal(kb, []byte("\x1b[O")) {
		_, _ = s.pty.Write(kb)
		return
	}

	// ghost accept: right/end/ctrl-e with a pending ghost
	if s.cfg.UIMode() != render.PopupUI && s.ghostTail != "" && isGhostAccept(kb) {
		s.insertTail(s.ghostTail)
		s.ghostTail = ""
		s.popup = popupHidden
		return
	}

	// popup bindings while visible
	if s.popup == popupVisible {
		switch {
		case s.cfg.Bindings.Matches("next_suggestion", kb):
			s.navigated = true
			if s.activeIdx < len(s.ranked)-1 {
				s.activeIdx++
				s.redrawUI()
			}
			return
		case s.navigated && s.cfg.Bindings.Matches("previous_suggestion", kb):
			if s.activeIdx > 0 {
				s.activeIdx--
				s.redrawUI()
			}
			return
		case s.cfg.Bindings.Matches("accept_suggestion", kb):
			if s.activeIdx < len(s.ranked) {
				s.acceptRanked(s.activeIdx)
				return
			}
		case s.cfg.Bindings.Matches("dismiss_suggestions", kb):
			s.popup = popupDismissed
			s.renderer.Clear(&s.outBuf)
			s.ghostTail = ""
			// KEY: the shell must not see this Esc: readline would take it as
			// the Meta prefix of the next key (Up then types "[A").
			return
		case bytes.Equal(kb, []byte("\r")) || bytes.Equal(kb, []byte{0x03}):
			s.popup = popupHidden
			// fall through to forwarding
		default:
			s.popup = popupHidden
			// fall through
		}
	}

	// forward to the shell
	//
	// KEY: a line recalled from history opens no popup, or the popup would
	// capture the next Up/Down and history would stop at that line.
	s.noPopup = isHistoryKey(kb)
	s.needRepaint = false
	// The popup stays up while typing (the next result redraws it in place);
	// it goes when the line is submitted or a history line comes back.
	if s.noPopup || bytes.ContainsAny(kb, "\r\n") || bytes.Contains(kb, []byte{0x03}) {
		s.renderer.Clear(&s.outBuf)
	} else {
		s.renderer.ClearGhost(&s.outBuf)
	}
	s.ghostTail = ""
	s.awaitEcho = true
	s.echoModel = s.modelEdit(kb)
	if bytes.ContainsAny(kb, "\r\n") || bytes.Contains(kb, []byte{0x03}) {
		s.submitting = true
		s.recordUsage()
	}
	s.write(s.pty, kb)
}

// modelEdit predicts the post-echo line state for common keys; nil means
// "unknown, release the gate on any observed change".
//
// KEY: when several keys are forwarded before any echo arrives (paste,
// fast typing), each prediction must CHAIN onto the pending model —
// rebuilding from the observed state each time predicts only the last
// key and the gate never releases.
func (s *Session) modelEdit(kb []byte) *editState {
	cmd := []rune{}
	off := 0
	if s.echoModel != nil {
		cmd = []rune(s.echoModel.command)
		off = s.echoModel.offset
	} else {
		st := s.tracker.State()
		cmd = []rune(st.Command)
		off = st.CursorOffset
	}
	if len(kb) == 1 {
		switch kb[0] {
		case 0x7f, 0x08: // backspace
			if off > 0 {
				cmd = append(cmd[:off-1], cmd[off:]...)
				off--
			}
			return &editState{command: string(cmd), offset: off}
		case 0x15: // ctrl-u kill line
			return &editState{command: string(cmd[off:]), offset: 0}
		case 0x01: // ctrl-a
			return &editState{command: string(cmd), offset: 0}
		case 0x05: // ctrl-e
			return &editState{command: string(cmd), offset: len(cmd)}
		default:
			if kb[0] >= 0x20 && kb[0] != 0x7f {
				// printable ascii: echo advances the line
				cmd = append(cmd[:off], append([]rune(string(kb)), cmd[off:]...)...)
				return &editState{command: string(cmd), offset: off + 1}
			}
		}
	}
	if bytes.HasPrefix(kb, []byte("\x1b[C")) { // right arrow
		if off < len(cmd) {
			off++
		}
		return &editState{command: string(cmd), offset: off}
	}
	if bytes.HasPrefix(kb, []byte("\x1b[D")) { // left arrow
		if off > 0 {
			off--
		}
		return &editState{command: string(cmd), offset: off}
	}
	if kb[0] == 0x1b && len(kb) == 1 {
		return &editState{command: string(cmd), offset: off} // lone ESC: no-op
	}
	// multi-byte printable utf-8
	if len(kb) > 1 && kb[0] >= 0x20 && !bytes.HasPrefix(kb, []byte{0x1b}) {
		cmd = append(cmd[:off], append([]rune(string(kb)), cmd[off:]...)...)
		return &editState{command: string(cmd), offset: off + len([]rune(string(kb)))}
	}
	return nil
}

// echoResolved checks whether the shell finished echoing the last key.
func (s *Session) echoResolved() bool {
	if !s.awaitEcho {
		return true
	}
	st := s.tracker.State()
	if s.echoModel != nil {
		if st.Command == s.echoModel.command && st.CursorOffset == s.echoModel.offset {
			s.awaitEcho = false
			s.echoModel = nil
			return true
		}
		// The shell echoed something OTHER than the prediction (a redraw,
		// a fish abbreviation, completion widgets). Release when the
		// observed line moved past the pre-forward snapshot, or when the
		// model is long stale — never wedge the gate on a wrong guess.
		if st.Command != s.preForwardCommand || time.Since(s.forwardedAt) > 250*time.Millisecond {
			s.awaitEcho = false
			s.echoModel = nil
			return true
		}
		return false
	}
	// unknown key: any change to the line releases the gate
	if st.Command != s.preForwardCommand {
		s.awaitEcho = false
		return true
	}
	return time.Since(s.forwardedAt) > 150*time.Millisecond
}

// insertTail writes an accepted tail to the PTY (accept = synthetic input).
func (s *Session) insertTail(tail string) {
	s.renderer.ClearGhost(&s.outBuf)
	s.write(s.pty, []byte(tail))
	s.awaitEcho = true
	cmd := []rune(s.tracker.State().Command)
	off := s.tracker.State().CursorOffset
	cmd = append(cmd[:off], append([]rune(tail), cmd[off:]...)...)
	s.echoModel = &editState{command: string(cmd), offset: off + len([]rune(tail))}
}

// acceptRanked inserts the selected popup suggestion plus a trailing space
// (unless it is a folder or carries a {cursor} marker).
func (s *Session) acceptRanked(idx int) {
	if idx >= len(s.ranked) {
		return
	}
	sugg := s.ranked[idx]
	typed := s.tracker.CommandBeforeCursor()
	insert := sugg.Name
	if sugg.InsertValue != nil {
		insert = *sugg.InsertValue
	}
	if sugg.External || sugg.Type == spec.TypeFile || sugg.Type == spec.TypeFolder {
		insert = quoteFor(insert, s.shell)
	}
	// strip the typed partial: replacement, not append
	partial := ""
	if toks := spec.ParseCommandFor(typed, s.engineFlavor()); len(toks) > 0 && !toks[len(toks)-1].Complete {
		partial = toks[len(toks)-1].Token
	}
	if strings.HasPrefix(strings.ToLower(insert), strings.ToLower(partial)) && partial != "" {
		insert = insert[len(partial):]
	}
	if sugg.Type == spec.TypeFolder || strings.Contains(insert, "{cursor}") {
		// no trailing space for folders / cursor placements
	} else {
		insert += " "
	}
	if i := strings.Index(insert, "{cursor}"); i >= 0 {
		caret := len([]rune(insert[i+len("{cursor}"):]))
		insert = strings.ReplaceAll(insert, "{cursor}", "")
		insert += strings.Repeat("\x1b[D", caret)
	}
	insert = stripControl(insert)
	s.popup = popupHidden
	s.insertTail(insert)
}

func (s *Session) recordUsage() {
	line := s.tracker.State().Command
	if s.usage == nil || strings.TrimSpace(line) == "" {
		return
	}
	s.usage.RecordExecution(line, s.tracker.CWD())
}

// ---- suggestion plumbing ----

type suggestResponse struct {
	seq        int64
	completion suggest.Completion
	typed      string
	err        error
}

func (s *Session) engineFlavor() spec.ShellFlavor {
	switch s.shell {
	case history.Fish:
		return spec.FlavorFish
	default:
		return spec.FlavorPosix
	}
}

// maybeRequest schedules completion work when the tracked line changed.
func (s *Session) maybeRequest() {
	if s.engine == nil { // engine still building in the background
		return
	}
	if s.tracker.TerminalAppActive() || !s.tracker.HasPromptAnchor() {
		s.debug("skip: terminalApp=%v anchor=%v", s.tracker.TerminalAppActive(), s.tracker.HasPromptAnchor())
		return
	}
	if s.submitting {
		s.debug("skip: submitting")
		return
	}
	if !s.echoResolved() {
		s.debug("skip: awaiting echo (model=%q off=%d observed=%q off=%d)",
			editCmd(s.echoModel), editOff(s.echoModel), s.tracker.State().Command, s.tracker.State().CursorOffset)
		return
	}
	typed := s.tracker.CommandBeforeCursor()
	if typed == s.haveResultFor {
		return // request already in flight or answered for this exact text
	}
	if strings.TrimSpace(typed) == "" {
		s.lastTyped = typed
		s.haveResultFor = typed // empty is an answer too — no re-request loop
		s.ranked = nil
		s.ghostTail = ""
		s.argHint = nil
		s.popup = popupHidden
		s.renderer.Clear(&s.outBuf)
		return
	}
	s.lastTyped = typed
	s.haveResultFor = typed
	s.debug("request: typed=%q cursorCol=%d", typed, s.tracker.State().CursorCol)
	cwd := s.tracker.CWD()
	if runtime.GOOS == "windows" {
		cwd = msysToWindows(cwd)
	}
	s.requestComplete(typed, cwd)
}

// msysToWindows turns a Git Bash path (/d/demo) into D:/demo so generators
// and file suggestions can run there; other paths pass unchanged.
func msysToWindows(cwd string) string {
	if len(cwd) < 2 || cwd[0] != '/' || len(cwd) > 2 && cwd[2] != '/' {
		return cwd
	}
	c := cwd[1]
	if (c < 'a' || c > 'z') && (c < 'A' || c > 'Z') {
		return cwd
	}
	rest := cwd[2:]
	if rest == "" {
		rest = "/"
	}
	return strings.ToUpper(cwd[1:2]) + ":" + rest
}

// awaitFreshResult gives a request made this pass a moment to answer, so
// its popup goes out in the same write as the echo that caused it.
//
// KEY: Windows' pseudo-console paints at most once per ~15.6 ms; written
// apart, echo and popup land in two paints and the popup shows a frame
// late. A result usually takes well under a millisecond; a slow one
// (generators) holds the echo back 4 ms at most.
func (s *Session) awaitFreshResult(resCh <-chan suggestResponse) {
	select {
	case res := <-resCh:
		s.applyResponse(res)
	case <-time.After(4 * time.Millisecond):
	}
}

func (s *Session) requestComplete(line, cwd string) {
	s.justRequested = true
	s.reqMu.Lock()
	s.reqSeq++
	seq := s.reqSeq
	s.pending = line
	s.reqMu.Unlock()
	go func() {
		c := s.engine.Completion(context.Background(), line, cwd)
		s.resCh <- suggestResponse{seq: seq, completion: c, typed: line}
	}()
}

func (s *Session) applyResponse(res suggestResponse) {
	s.reqMu.Lock()
	if res.seq != s.reqSeq {
		s.reqMu.Unlock()
		s.debug("drop stale response seq=%d want=%d", res.seq, s.reqSeq)
		return // stale
	}
	s.reqMu.Unlock()
	s.debug("response: %d suggestions, active=%v", len(res.completion.Suggestions), res.completion.ActiveToken != nil)
	s.ranked = res.completion.Suggestions
	s.argHint = res.completion.ArgumentDescription
	s.activeIdx = 0
	s.navigated = false
	if len(s.ranked) == 0 {
		s.ghostTail = s.histTail(res.typed)
		if s.ghostTail == "" {
			s.renderer.Clear(&s.outBuf)
			s.popup = popupHidden
		}
	} else {
		top := s.ranked[0]
		partial := ""
		if res.completion.ActiveToken != nil {
			partial = res.completion.ActiveToken.Token
		} else if !strings.HasSuffix(res.typed, " ") {
			s.ghostTail = s.histTail(res.typed)
			return
		}
		name := top.Name
		if top.MatchName != "" {
			name = top.MatchName
		}
		if tail, ok := spec.CITail(name, partial); ok {
			s.ghostTail = tail
		} else {
			s.ghostTail = s.histTail(res.typed)
		}
	}
	s.redrawUI()
}

func (s *Session) histTail(line string) string {
	if strings.TrimSpace(line) == "" {
		return ""
	}
	tail, ok := s.usage.BestTail(line)
	if !ok {
		return ""
	}
	return tail
}

func (s *Session) redrawUI() {
	if s.tracker.TerminalAppActive() || !s.tracker.CursorAtCommandEnd() {
		s.debug("redraw skipped: atEnd=%v command=%q off=%d ghost=%q",
			s.tracker.CursorAtCommandEnd(), s.tracker.State().Command, s.tracker.State().CursorOffset, s.ghostTail)
		s.renderer.Clear(&s.outBuf)
		return
	}
	st := s.tracker.State()
	mode := s.cfg.UIMode()

	// ghost half (ghost + hybrid)
	if mode != render.PopupUI && s.ghostTail != "" {
		s.renderer.ClearGhost(&s.outBuf)
		s.renderer.DrawGhost(&s.outBuf, s.ghostTail, st.CursorCol, s.tracker.Screen().Cols())
	} else {
		s.renderer.ClearGhost(&s.outBuf)
	}

	// popup half (popup + hybrid)
	if mode != render.GhostUI && len(s.ranked) > 0 && s.popup != popupDismissed && !s.noPopup {
		s.popup = popupVisible // fresh results re-arm the popup
		s.renderer.DrawPopup(&s.outBuf, s.tracker, s.ranked, s.activeIdx, s.argHint, s.wordStartCol())
	} else if len(s.ranked) == 0 {
		s.renderer.Clear(&s.outBuf)
	}
}

// wordStartCol is the screen column where the word before the cursor
// starts (the cursor itself after a space): the popup's anchor.
func (s *Session) wordStartCol() int {
	typed := s.tracker.CommandBeforeCursor()
	word := typed[strings.LastIndexAny(typed, " \t")+1:]
	return max(s.tracker.State().CursorCol-runewidth.StringWidth(word), 0)
}

func (s *Session) write(w io.Writer, b []byte) {
	_, _ = w.Write(b)
	s.tracker.NoteKey()
	s.preForwardCommand = s.tracker.State().Command
	s.forwardedAt = time.Now()
}

// debug logs to $WIS_DEBUG when set — the live-session triage tool.
// KEY: the fd is opened once; each line is a single write(2). Opening the
// file per line perturbs loop timing enough to mask races.
func (s *Session) debug(format string, args ...any) {
	path := os.Getenv("WIS_DEBUG")
	if path == "" {
		return
	}
	s.debugOnce.Do(func() {
		f, err := os.OpenFile(path, os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0o644)
		if err == nil {
			s.debugFile = f
		}
	})
	if s.debugFile == nil {
		return
	}
	fmt.Fprintf(s.debugFile, "[%s] ", time.Now().Format("15:04:05.000"))
	fmt.Fprintf(s.debugFile, format+"\n", args...)
}

func editCmd(m *editState) string {
	if m == nil {
		return "<nil>"
	}
	return m.command
}

func editOff(m *editState) int {
	if m == nil {
		return -1
	}
	return m.offset
}

// ---- key helpers ----

func isGhostAccept(kb []byte) bool {
	switch string(kb) {
	case "\x1b[C", "\x1bOC", "\x1b[F", "\x1bOF", "\x1b[4~", "\x05":
		return true
	}
	return false
}

// isHistoryKey: the shells' keys for walking history.
func isHistoryKey(kb []byte) bool {
	switch string(kb) {
	case "\x1b[A", "\x1b[B", "\x1bOA", "\x1bOB", "\x10", "\x0e": // Up, Down, Ctrl-P, Ctrl-N
		return true
	}
	return false
}

// splitKeys frames raw stdin bytes into whole key units (escape sequences
// and utf-8 runes stay together).
func splitKeys(b []byte) [][]byte {
	var out [][]byte
	i := 0
	for i < len(b) {
		n := keyLen(b[i:])
		if n <= 0 {
			n = 1
		}
		out = append(out, b[i:min(i+n, len(b))])
		i += n
	}
	return out
}

func keyLen(b []byte) int {
	if len(b) == 0 {
		return 0
	}
	if b[0] == 0x1b {
		if len(b) == 1 {
			return 1
		}
		switch b[1] {
		case '[':
			for i := 2; i < len(b); i++ {
				if b[i] >= 0x40 && b[i] <= 0x7e {
					return i + 1
				}
			}
			return 1 // truncated CSI: treat ESC as lone
		case 'O':
			return min(3, len(b))
		default:
			return 2 // alt+char
		}
	}
	if b[0] < 0x80 {
		return 1
	}
	// utf-8 length by lead byte
	switch {
	case b[0]&0xe0 == 0xc0:
		return min(2, len(b))
	case b[0]&0xf0 == 0xe0:
		return min(3, len(b))
	case b[0]&0xf8 == 0xf0:
		return min(4, len(b))
	default:
		return 1
	}
}

// ---- quoting on accept ----

// quoteFor wraps external data (git refs, script names, paths) so a value
// containing shell metacharacters can never execute on insertion.
func quoteFor(val string, shell history.Shell) string {
	if !needsQuoting(val) {
		return val
	}
	switch shell {
	case history.Fish:
		v := strings.ReplaceAll(val, "\\", "\\\\")
		v = strings.ReplaceAll(v, "'", "\\'")
		return "'" + v + "'"
	default:
		return "'" + strings.ReplaceAll(val, "'", `'\''`) + "'"
	}
}

func needsQuoting(s string) bool {
	if s == "" {
		return false
	}
	for _, r := range s {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') ||
			r == '-' || r == '_' || r == '.' || r == '/' || r == ':' || r == '@' || r == '+' || r == '=') {
			return true
		}
	}
	return false
}

func stripControl(s string) string {
	var b strings.Builder
	for _, r := range s {
		if r >= 0x20 && r != 0x7f {
			b.WriteRune(r)
		}
	}
	return b.String()
}

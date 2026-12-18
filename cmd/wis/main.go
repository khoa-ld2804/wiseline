// wis — IDE-style shell autocomplete, no Node runtime.
//
// A terminal-native reimplementation of the inshellisense behavior over
// the Fig completion-spec corpus.
package main

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"

	"github.com/khoa-ld2804/wiseline/internal/config"
	"github.com/khoa-ld2804/wiseline/internal/history"
	"github.com/khoa-ld2804/wiseline/internal/session"
	"github.com/khoa-ld2804/wiseline/internal/spec"
	"github.com/khoa-ld2804/wiseline/internal/suggest"
)

const version = "0.1.0-alpha.15"

func usage() string {
	return strings.TrimSpace(`
wis — IDE-style shell autocomplete (no Node runtime)

Usage:
  wis start [--shell bash|zsh|fish|pwsh|cmd] [--ui ghost|popup|hybrid]  wrap a shell session
  wis init <shell> [--install-rc]                             print / install the rc snippet
                                                             shells: bash zsh fish pwsh (pwsh: auto-wraps every
                                                             new PowerShell window; falls back to plain shell if wis breaks)
  wis complete '<line>' [--text] [--cwd DIR] [--shell SHELL]  offline completion query
  wis specs list [--plain]                                   list bundled spec names
  wis doctor                                                 health checks
  wis --version | -v                                         print version`)
}

func main() {
	args := os.Args[1:]
	if len(args) == 0 {
		// Bare invocation: show what this thing can do, not a cryptic
		// session error. The rc hooks always pass an explicit subcommand.
		fmt.Println(usage())
		return
	}
	switch args[0] {
	case "-v", "--version":
		fmt.Println("wis " + version)
	case "-h", "--help":
		fmt.Println(usage())
	case "start":
		cmdStart(args[1:])
	case "init":
		cmdInit(args[1:])
	case "complete":
		cmdComplete(args[1:])
	case "specs":
		if len(args) > 1 && args[1] == "list" {
			cmdSpecsList(args[2:])
		} else {
			fmt.Fprintln(os.Stderr, "wis: unknown specs subcommand")
			os.Exit(2)
		}
	case "doctor":
		cmdDoctor()
	default:
		fmt.Fprintf(os.Stderr, "wis: unknown command %q\nRun `wis --help` for usage.\n", args[0])
		os.Exit(2)
	}
}

func flagValue(args []string, names ...string) (string, []string) {
	for i := 0; i < len(args); i++ {
		for _, n := range names {
			if args[i] == n && i+1 < len(args) {
				return args[i+1], append(args[:i:i], args[i+2:]...)
			}
			if strings.HasPrefix(args[i], n+"=") {
				return strings.TrimPrefix(args[i], n+"="), append(args[:i:i], args[i+1:]...)
			}
		}
	}
	return "", args
}

func hasFlag(args []string, name string) (bool, []string) {
	for i, a := range args {
		if a == name {
			return true, append(args[:i:i], args[i+1:]...)
		}
	}
	return false, args
}

func detectShell() history.Shell {
	switch {
	case os.Getenv("FISH_VERSION") != "":
		return history.Fish
	case os.Getenv("ZSH_VERSION") != "":
		return history.Zsh
	case os.Getenv("BASH_VERSION") != "":
		return history.Bash
	}
	if sh := os.Getenv("SHELL"); sh != "" {
		base := strings.TrimSuffix(filepath.Base(sh), ".exe")
		switch history.Shell(base) {
		case history.Bash, history.Zsh, history.Fish, history.Pwsh:
			return history.Shell(base)
		}
	}
	if runtime.GOOS == "windows" {
		return history.Pwsh
	}
	return history.Bash
}

func parseShell(name string) history.Shell {
	switch strings.ToLower(name) {
	case "bash":
		return history.Bash
	case "zsh":
		return history.Zsh
	case "fish":
		return history.Fish
	case "pwsh", "powershell":
		return history.Pwsh
	case "":
		return detectShell()
	default:
		return history.Shell(name)
	}
}

func cmdStart(args []string) {
	if config.Active() {
		fmt.Println("wiseline session [live]")
		return
	}
	ui, rest := flagValue(args, "--ui")
	shellName, rest := flagValue(rest, "--shell", "-s")
	cfg := config.Load()
	if ui != "" {
		cfg.UI = ui
	}
	shell := parseShell(shellName)
	if v, _ := hasFlag(rest, "-V"); v {
		fmt.Fprintf(os.Stderr, "wis: ui=%s shell=%s\n", cfg.UI, shell)
	}
	os.Exit(session.Run(cfg, shell))
}

func cmdInit(args []string) {
	installRC, rest := hasFlag(args, "--install-rc")
	shellName, rest := flagValue(rest, "--shell", "-s")
	shell := parseShell(shellName)
	if len(rest) > 0 && rest[0] != "--" {
		shell = parseShell(rest[0])
	}
	snippet := initSnippet(shell)
	if shell == history.Cmd {
		// cmd has no rc file: its integration is the PROMPT marker
		// injection `wis start` applies itself (AutoRun registry keys
		// would be the only hook, and writing those is invasive).
		fmt.Fprintln(os.Stderr, "wis: cmd has no rc file — start it with: wis start --shell cmd")
		os.Exit(1)
	}
	if !installRC {
		fmt.Print(snippet)
		return
	}
	// PowerShell profiles differ per edition (pwsh 7 / Windows
	// PowerShell 5.1) and may sit in a redirected Documents folder;
	// install into every candidate instead of guessing one, creating
	// files that do not exist yet (a fresh Windows box has none).
	// KEY: this branch must run before rcPath — rcPath has no single
	// file for pwsh, and checking it first made `init pwsh --install-rc`
	// (what install.ps1 runs) fail with "cannot resolve the rc path".
	var targets []string
	if shell == history.Pwsh {
		targets = pwshProfilePaths()
		if len(targets) == 0 {
			fmt.Fprintf(os.Stderr, "wis: cannot resolve a PowerShell profile path\n")
			os.Exit(1)
		}
		for _, p := range targets {
			if err := installSnippet(p, snippet); err != nil {
				fmt.Fprintf(os.Stderr, "wis: %v\n", err)
				os.Exit(1)
			}
		}
		fmt.Printf("wis: installed into %s\n", strings.Join(targets, ", "))
		fmt.Println("wis: verify with: pwsh -Command 'Get-Content $PROFILE' (open a NEW terminal to activate)")
		return
	}
	rc := rcPath(shell)
	if rc == "" {
		fmt.Fprintf(os.Stderr, "wis: cannot resolve the rc path for %s\n", shell)
		os.Exit(1)
	}
	if err := installSnippet(rc, snippet); err != nil {
		fmt.Fprintf(os.Stderr, "wis: %v\n", err)
		os.Exit(1)
	}
	fmt.Printf("wis: installed into %s — open a new terminal to try it\n", rc)
}

// installSnippet appends the snippet to path unless already present,
// creating the file (and its directory) when missing. An older wiseline
// block (same markers, different body) is replaced in place: appending
// would leave the old hook first in the file, and it would keep running.
func installSnippet(path, snippet string) error {
	if data, err := os.ReadFile(path); err == nil {
		if strings.Contains(string(data), strings.TrimSpace(snippet)) {
			fmt.Printf("wis: already installed in %s\n", path)
			return nil
		}
		if updated, ok := replaceBlock(string(data), strings.TrimSpace(snippet)); ok {
			fmt.Printf("wis: updated the wiseline block in %s\n", path)
			return os.WriteFile(path, []byte(updated), 0o644)
		}
		f, err := os.OpenFile(path, os.O_APPEND|os.O_WRONLY, 0o644)
		if err != nil {
			return err
		}
		defer f.Close()
		_, err = f.WriteString(snippet)
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	f, err := os.OpenFile(path, os.O_CREATE|os.O_WRONLY, 0o644)
	if err != nil {
		return err
	}
	defer f.Close()
	_, err = f.WriteString(snippet)
	return err
}

const (
	initBlockStart = "# >>> wiseline init >>>"
	initBlockEnd   = "# <<< wiseline init <<<"
)

// replaceBlock swaps the existing marked init block in rc for block (which
// carries its own markers). ok is false when rc has no complete block.
func replaceBlock(rc, block string) (string, bool) {
	start := strings.Index(rc, initBlockStart)
	if start < 0 {
		return "", false
	}
	end := strings.Index(rc[start:], initBlockEnd)
	if end < 0 {
		return "", false
	}
	end += start + len(initBlockEnd)
	return rc[:start] + block + rc[end:], true
}

// pwshProfilePaths lists every profile a PowerShell edition on this
// machine reads: pwsh 7 and Windows PowerShell 5.1, under the local
// Documents and (when redirected) the OneDrive Documents folder. Only
// folders that already exist are listed, so a stock box without pwsh 7
// gets exactly the 5.1 profile.
func pwshProfilePaths() []string {
	var roots []string
	if od := os.Getenv("OneDrive"); od != "" {
		if _, err := os.Stat(filepath.Join(od, "Documents")); err == nil {
			roots = append(roots, filepath.Join(od, "Documents"))
		}
	}
	if home, err := os.UserHomeDir(); err == nil {
		docs := filepath.Join(home, "Documents")
		if _, err := os.Stat(docs); err == nil {
			roots = append(roots, docs)
		}
	}
	var out []string
	for _, r := range roots {
		for _, ed := range []string{"PowerShell", "WindowsPowerShell"} {
			dir := filepath.Join(r, ed)
			if _, err := os.Stat(dir); err != nil {
				continue // edition not present on this machine
			}
			out = append(out, filepath.Join(dir, "Microsoft.PowerShell_profile.ps1"))
		}
	}
	return out
}

func initSnippet(shell history.Shell) string {
	// Self-contained rc snippet: wraps interactive terminal sessions only.
	//
	// Every guard below exists because a hook that fires too eagerly breaks
	// something outside wiseline:
	//   - `-t 0 && -t 1` / isatty: tools run `bash -i -c '...'` with no
	//     terminal (editor and agent shell snapshots). Without a TTY
	//     `wis start` refuses ("start from an interactive terminal"), and
	//     the tool's command never runs.
	//   - BASH_EXECUTION_STRING / ZSH_EXECUTION_STRING: launchers such as
	//     `bash -i -c "claude; exec bash"` must run their command first; the
	//     shell they exec afterwards gets wrapped.
	//   - `wis start ... && exit` instead of `exec`: if wis fails to start,
	//     the user keeps a plain shell rather than a window that closes.
	switch shell {
	case history.Bash:
		return "\n\n# >>> wiseline init >>>\n" +
			"# Wrap only a real interactive terminal: no TTY or a -c command means a\n" +
			"# tool or launcher is running bash; if wis fails you keep a plain shell.\n" +
			"if [[ $- == *i* ]] && [[ -t 0 && -t 1 ]] && [[ -z \"${BASH_EXECUTION_STRING:-}\" ]] \\\n" +
			"   && [[ -z \"${WISTERM:-}\" ]] && [[ -z \"${WISELINE:-}\" ]] \\\n" +
			"   && [[ -z \"${ISTERM:-}\" ]] && command -v wis >/dev/null 2>&1; then\n" +
			"    wis start --shell bash && exit\n" +
			"fi\n# <<< wiseline init <<<\n"
	case history.Zsh:
		return "\n\n# >>> wiseline init >>>\n" +
			"# Wrap only a real interactive terminal: no TTY or a -c command means a\n" +
			"# tool or launcher is running zsh; if wis fails you keep a plain shell.\n" +
			"if [[ -o interactive ]] && [[ -t 0 && -t 1 ]] && [[ -z \"${ZSH_EXECUTION_STRING:-}\" ]] \\\n" +
			"   && [[ -z \"${WISTERM:-}\" ]] && [[ -z \"${WISELINE:-}\" ]] \\\n" +
			"   && [[ -z \"${ISTERM:-}\" ]] && (( $+commands[wis] )); then\n" +
			"    wis start --shell zsh && exit\n" +
			"fi\n# <<< wiseline init <<<\n"
	case history.Fish:
		return "\n\n# >>> wiseline init >>>\n" +
			"# Wrap only a real interactive terminal; if wis fails you keep a plain shell.\n" +
			"if status is-interactive; and test -t 0; and test -t 1\n" +
			"    and test -z \"$WISTERM\"; and test -z \"$ISTERM\"; and type -q wis\n" +
			"    wis start --shell fish; and exit\n" +
			"end\n# <<< wiseline init <<<\n"
	case history.Pwsh:
		// PowerShell has no exec(): run the wrapper, then exit when it
		// finished cleanly. A nonzero exit (missing/broken wis) falls
		// through to `return` — you land in a plain shell instead of a
		// closed window. KEY: `exit` in a profile ends only the profile
		// script; [Environment]::Exit ends PowerShell itself.
		// KEY: UserInteractive is also true for `pwsh -Command ...` run
		// from a console, so the profile would swallow every scripted
		// PowerShell call. Only a bare console (no arguments beyond
		// -NoLogo/-Login, no redirected IO) is wrapped.
		return "\n\n# >>> wiseline init >>>\n" +
			"# Wrap only a bare interactive console: any extra argument (-Command,\n" +
			"# -File, -NonInteractive, ...) or redirected IO means a tool is running it.\n" +
			"if (-not $env:WISELINE -and -not $env:WISTERM -and -not $env:ISTERM -and `\n" +
			"    $Host.Name -eq 'ConsoleHost' -and [Environment]::UserInteractive -and `\n" +
			"    -not [Console]::IsInputRedirected -and -not [Console]::IsOutputRedirected -and `\n" +
			"    -not ([Environment]::GetCommandLineArgs() | Select-Object -Skip 1 | Where-Object { $_ -notmatch '^-(NoLogo|Login|l)$' }) -and `\n" +
			"    (Get-Command wis -ErrorAction SilentlyContinue)) {\n" +
			"    & wis start --shell pwsh\n" +
			"    if ($LASTEXITCODE -ne 0) { return }\n" +
			"    [Environment]::Exit(0)\n" +
			"}\n# <<< wiseline init <<<\n"
	default:
		return ""
	}
}

func rcPath(shell history.Shell) string {
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	switch shell {
	case history.Bash:
		return filepath.Join(home, ".bashrc")
	case history.Zsh:
		return filepath.Join(home, ".zshrc")
	case history.Fish:
		return filepath.Join(home, ".config", "fish", "config.fish")
	default:
		return ""
	}
}

// completeJSON is the `wis complete` output schema (upstream-compatible).
type completeJSON struct {
	Suggestions         []suggestionJSON `json:"suggestions"`
	ActiveToken         *activeTokenJSON `json:"activeToken"`
	ArgumentDescription *string          `json:"argumentDescription,omitempty"`
}

type suggestionJSON struct {
	Name        string   `json:"name"`
	Description *string  `json:"description"`
	Icon        string   `json:"icon"`
	AllNames    []string `json:"allNames"`
	Priority    int      `json:"priority"`
	Type        string   `json:"type"`
}

type activeTokenJSON struct {
	Token       string `json:"token"`
	TokenLength int    `json:"tokenLength"`
	Complete    bool   `json:"complete"`
	IsOption    bool   `json:"isOption"`
}

func cmdComplete(args []string) {
	textOnly, rest := hasFlag(args, "--text")
	cwd, rest := flagValue(rest, "--cwd")
	shellName, rest := flagValue(rest, "--shell", "-s")
	// everything after the first non-flag arg is the line
	line := ""
	for i, a := range rest {
		if !strings.HasPrefix(a, "--") {
			line = strings.Join(rest[i:], " ")
			break
		}
	}
	if line == "" {
		fmt.Fprintln(os.Stderr, "wis: complete needs a command line, e.g. wis complete 'git ch'")
		os.Exit(2)
	}
	if cwd == "" {
		cwd, _ = os.Getwd()
	}
	reg, err := spec.NewWiscRegistry()
	if err != nil {
		fmt.Fprintf(os.Stderr, "wis: %v\n", err)
		os.Exit(1)
	}
	engine := &suggest.Engine{
		Registry: reg,
		History:  history.NewStore(parseShell(shellName), ""),
		Offline:  true,
		Shell:    parseShell(shellName),
	}
	c := engine.Completion(context.Background(), line, cwd)
	if textOnly {
		if tail, ok := engine.GhostTail(line, cwd); ok {
			fmt.Println(tail)
		}
		return
	}
	out := completeJSON{Suggestions: []suggestionJSON{}, ArgumentDescription: c.ArgumentDescription}
	for _, s := range c.Suggestions {
		desc := s.Description
		allNames := s.AllNames
		if len(allNames) == 0 {
			allNames = []string{s.Name}
		}
		icon := ""
		if s.Icon != nil {
			icon = *s.Icon
		}
		prio := 50
		if s.Priority != nil {
			prio = int(*s.Priority)
		}
		out.Suggestions = append(out.Suggestions, suggestionJSON{
			Name:        s.Name,
			Description: desc,
			Icon:        icon,
			AllNames:    allNames,
			Priority:    prio,
			Type:        string(s.Type),
		})
	}
	if c.ActiveToken != nil {
		out.ActiveToken = &activeTokenJSON{
			Token:       c.ActiveToken.Token,
			TokenLength: c.ActiveToken.TokenLength,
			Complete:    c.ActiveToken.Complete,
			IsOption:    c.ActiveToken.IsOption,
		}
	}
	enc := json.NewEncoder(os.Stdout)
	enc.SetEscapeHTML(false)
	_ = enc.Encode(out)
}

func cmdSpecsList(args []string) {
	plain, rest := hasFlag(args, "--plain")
	_, rest = flagValue(rest, "--shell", "-s")
	reg, err := spec.NewWiscRegistry()
	if err != nil {
		fmt.Fprintf(os.Stderr, "wis: %v\n", err)
		os.Exit(1)
	}
	if plain {
		for _, n := range reg.Names() {
			if !strings.Contains(n, "/") {
				fmt.Println(n)
			}
		}
		return
	}
	names := reg.Names()
	out, _ := json.Marshal(names)
	fmt.Println(string(out))
}

func cmdDoctor() {
	fmt.Println("wiseline " + version)
	fmt.Printf("session    %s\n", map[bool]string{true: "live", false: "not in a wrapped session"}[config.Active()])
	if p, err := config.Path(); err == nil {
		if _, err := os.Stat(p); err == nil {
			fmt.Printf("config     %s (present)\n", p)
		} else {
			fmt.Printf("config     %s (absent — defaults)\n", p)
		}
	}
	reg, err := spec.NewWiscRegistry()
	if err != nil {
		fmt.Printf("specs      FAILED: %v\n", err)
	} else {
		total := len(reg.Names())
		fmt.Printf("specs      %d bundled, git=%v\n", total, reg.Has("git"))
	}
	shell := detectShell()
	fmt.Printf("shell      %s\n", shell)
	if hf := historyCandidates(shell); hf != "" {
		fmt.Printf("history    %s\n", hf)
	}
	fmt.Println("runtime    pure Go — no Node.js")
}

func historyCandidates(shell history.Shell) string {
	if hf := os.Getenv("HISTFILE"); hf != "" {
		return hf
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return ""
	}
	switch shell {
	case history.Zsh:
		return filepath.Join(home, ".zsh_history")
	case history.Fish:
		return filepath.Join(home, ".local", "share", "fish", "fish_history")
	case history.Cmd:
		return "" // cmd.exe keeps no persistent history file
	default:
		return filepath.Join(home, ".bash_history")
	}
}

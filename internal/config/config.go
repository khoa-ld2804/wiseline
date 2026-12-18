// Package config loads wiseline's TOML configuration with upstream-compatible
// defaults.
package config

import (
	"bytes"
	"fmt"
	"os"
	"path/filepath"
	"strconv"
	"strings"

	"github.com/BurntSushi/toml"

	"github.com/khoa-ld2804/wiseline/internal/render"
)

// KeyBinding is one configurable UI key.
type KeyBinding struct {
	Key     string `toml:"key"`
	Shift   bool   `toml:"shift"`
	Control bool   `toml:"control"`
}

// Matches compares a raw key byte sequence against the binding.
// Named keys accept both CSI and SS3 forms; escape matches the exact lone ESC.
func (b KeyBinding) Matches(name string, kb []byte) bool {
	if strings.EqualFold(b.Key, name) || b.Key == "" {
		if b.Key == "" {
			return false
		}
	}
	key := strings.ToLower(b.Key)
	if strings.EqualFold(key, name) {
		switch key {
		case "down":
			return matchAny(kb, "\x1b[B", "\x1bOB")
		case "up":
			return matchAny(kb, "\x1b[A", "\x1bOA")
		case "right":
			return matchAny(kb, "\x1b[C", "\x1bOC")
		case "left":
			return matchAny(kb, "\x1b[D", "\x1bOD")
		case "tab":
			return len(kb) == 1 && kb[0] == '\t'
		case "escape", "esc":
			return len(kb) == 1 && kb[0] == 0x1b
		case "enter", "return":
			return len(kb) == 1 && kb[0] == '\r'
		default:
			// single letter / ctrl bindings
			if len(kb) == 1 && len(key) == 1 {
				return kb[0] == key[0]
			}
			if b.Control && len(kb) == 1 && len(key) == 1 {
				return kb[0] == key[0]&0x1f
			}
			return false
		}
	}
	return false
}

func matchAny(kb []byte, forms ...string) bool {
	for _, f := range forms {
		if string(kb) == f {
			return true
		}
	}
	return false
}

// Bindings is the UI key map.
type Bindings struct {
	NextSuggestion     KeyBinding `toml:"next_suggestion"`
	PreviousSuggestion KeyBinding `toml:"previous_suggestion"`
	AcceptSuggestion   KeyBinding `toml:"accept_suggestion"`
	DismissSuggestions KeyBinding `toml:"dismiss_suggestions"`
}

// Matches dispatch helpers used by the session.
func (b *Bindings) Matches(which string, kb []byte) bool {
	switch which {
	case "next_suggestion":
		return b.NextSuggestion.Matches("down", kb)
	case "previous_suggestion":
		return b.PreviousSuggestion.Matches("up", kb)
	case "accept_suggestion":
		return b.AcceptSuggestion.Matches("tab", kb)
	case "dismiss_suggestions":
		return b.DismissSuggestions.Matches("escape", kb)
	}
	return false
}

// Config is the resolved configuration.
type Config struct {
	UI                   string `toml:"ui"`
	MaxSuggestions       int    `toml:"max_suggestions"`
	UseNerdFont          bool   `toml:"use_nerd_font"`
	UseAliases           bool   `toml:"use_aliases"`
	DescriptionWidth     int    `toml:"description_width"`
	DescriptionHeight    int    `toml:"description_height"`
	TruncateDescriptions bool   `toml:"truncate_descriptions"`
	BoxBorderStyle       string `toml:"box_border_style"`
	ActiveBackground     string `toml:"active_suggestion_background_color"`
	PopupBackground      string `toml:"popup_background_color"`

	Bindings Bindings       `toml:"bindings"`
	Extra    map[string]any `toml:"-"`
}

// Default returns upstream-compatible defaults.
func Default() *Config {
	return &Config{
		UI:                   "hybrid",
		MaxSuggestions:       5,
		DescriptionWidth:     30,
		DescriptionHeight:    5,
		TruncateDescriptions: true,
		BoxBorderStyle:       "square",
		ActiveBackground:     "#7D56F4",
		PopupBackground:      "#262626",
		Bindings: Bindings{
			NextSuggestion:     KeyBinding{Key: "down"},
			PreviousSuggestion: KeyBinding{Key: "up"},
			AcceptSuggestion:   KeyBinding{Key: "tab"},
			DismissSuggestions: KeyBinding{Key: "escape"},
		},
	}
}

// Path returns the config file location.
func Path() (string, error) {
	if x := os.Getenv("WIS_CONFIG"); x != "" {
		return x, nil
	}
	if home, err := os.UserHomeDir(); err == nil {
		return filepath.Join(home, ".config", "wiseline", "rc.toml"), nil
	}
	return "", fmt.Errorf("no HOME")
}

// Load reads the config file over the defaults (invalid file: warn + skip).
func Load() *Config {
	cfg := Default()
	path, err := Path()
	if err != nil {
		return cfg
	}
	data, err := os.ReadFile(path)
	if err != nil {
		return cfg
	}
	var parsed Config
	if _, err := toml.Decode(string(data), &parsed); err != nil {
		fmt.Fprintf(os.Stderr, "wis: %s: %v (using defaults)\n", path, err)
		return cfg
	}
	merge(cfg, &parsed)
	return cfg
}

func merge(dst, src *Config) {
	if src.UI != "" {
		dst.UI = src.UI
	}
	if src.MaxSuggestions > 0 {
		dst.MaxSuggestions = src.MaxSuggestions
	}
	dst.UseNerdFont = dst.UseNerdFont || src.UseNerdFont
	dst.UseAliases = dst.UseAliases || src.UseAliases
	if src.DescriptionWidth >= 3 {
		dst.DescriptionWidth = src.DescriptionWidth
	}
	if src.DescriptionHeight >= 1 {
		dst.DescriptionHeight = src.DescriptionHeight
	}
	if src.TruncateDescriptions {
		dst.TruncateDescriptions = true
	}
	if src.BoxBorderStyle != "" {
		dst.BoxBorderStyle = strings.ToLower(src.BoxBorderStyle)
	}
	if src.ActiveBackground != "" {
		dst.ActiveBackground = src.ActiveBackground
	}
	if src.PopupBackground != "" {
		dst.PopupBackground = src.PopupBackground
	}
	if src.Bindings.NextSuggestion.Key != "" {
		dst.Bindings.NextSuggestion = src.Bindings.NextSuggestion
	}
	if src.Bindings.PreviousSuggestion.Key != "" {
		dst.Bindings.PreviousSuggestion = src.Bindings.PreviousSuggestion
	}
	if src.Bindings.AcceptSuggestion.Key != "" {
		dst.Bindings.AcceptSuggestion = src.Bindings.AcceptSuggestion
	}
	if src.Bindings.DismissSuggestions.Key != "" {
		dst.Bindings.DismissSuggestions = src.Bindings.DismissSuggestions
	}
}

// UIMode converts the ui string.
func (c *Config) UIMode() render.Mode {
	switch strings.ToLower(c.UI) {
	case "ghost":
		return render.GhostUI
	case "popup":
		return render.PopupUI
	default:
		return render.HybridUI
	}
}

// Active returns whether a wrapped session is live (re-entry guard).
//
// KEY: env vars alone lie. `exec bash` inherits WISTERM=1 from a dead
// wrapper, producing shells that LOOK wrapped but aren't. The real test:
// the environment says wiseline AND a `wis` process is still our ancestor.
func Active() bool {
	on := func(v string) bool { return v != "" && v != "0" && v != "false" }
	if !on(os.Getenv("WISTERM")) && !on(os.Getenv("WISELINE")) {
		return false
	}
	return hasWisAncestor()
}

// hasWisAncestor walks a few /proc parents looking for a wis process.
func hasWisAncestor() bool {
	p := os.Getppid()
	for range 6 {
		if p <= 1 {
			return false
		}
		b, err := os.ReadFile(fmt.Sprintf("/proc/%d/cmdline", p))
		if err != nil {
			return false
		}
		if bytes.Contains(b, []byte("wis")) {
			return true
		}
		// next ancestor
		st, err := os.ReadFile(fmt.Sprintf("/proc/%d/stat", p))
		if err != nil {
			return false
		}
		// stat: pid (comm) state ppid ... — find ppid after the closing paren
		part := st[strings.LastIndexByte(string(st), ')')+2:]
		fields := strings.Fields(string(part))
		if len(fields) < 2 {
			return false
		}
		pp, err := strconv.Atoi(fields[1])
		if err != nil {
			return false
		}
		p = pp
	}
	return false
}

package render

import (
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"strings"

	"github.com/natural-cupcake6472/wiseline/internal/spec"
)

func sprintf(format string, args ...any) string { return fmt.Sprintf(format, args...) }

func hashOf(s string) uint64 {
	h := fnv.New64a()
	h.Write([]byte(s))
	return h.Sum64()
}

func isTruecolor() bool {
	ct := os.Getenv("COLORTERM")
	return ct == "truecolor" || ct == "24bit"
}

func hexToRGB(hex string) (int, int, int) {
	hex = strings.TrimPrefix(hex, "#")
	if len(hex) != 6 {
		return 125, 86, 244 // #7D56F4
	}
	v := 0
	for _, c := range hex {
		v = v*16 + hexVal(byte(c))
	}
	return v >> 16 & 0xff, v >> 8 & 0xff, v & 0xff
}

func hexVal(c byte) int {
	switch {
	case c >= '0' && c <= '9':
		return int(c - '0')
	case c >= 'a' && c <= 'f':
		return int(c-'a') + 10
	case c >= 'A' && c <= 'F':
		return int(c-'A') + 10
	}
	return 0
}

// iconEmoji / iconNerd map suggestion types to glyphs. fig:// icon URLs map
// to the type glyphs when the spec carries no better hint.
var iconEmoji = map[spec.SuggestionType]string{
	spec.TypeFile:       "📄",
	spec.TypeFolder:     "📁",
	spec.TypeSubcommand: "📦",
	spec.TypeOption:     "🔗",
	spec.TypeArg:        "💲",
	spec.TypeMixin:      "🏝",
	spec.TypeShortcut:   "🔥",
	spec.TypeSpecial:    "⭐",
}

var iconNerd = map[spec.SuggestionType]string{
	spec.TypeFile:       "",
	spec.TypeFolder:     "",
	spec.TypeSubcommand: "",
	spec.TypeOption:     "",
	spec.TypeArg:        "",
	spec.TypeMixin:      "",
	spec.TypeShortcut:   "",
	spec.TypeSpecial:    "",
}

// figTypeIcons: fig://icon?type=<x> URL query -> glyph.
var figTypeEmoji = map[string]string{
	"folder":  "📁",
	"file":    "📄",
	"option":  "🔗",
	"command": "📦",
	"string":  "💲",
}

// IconFor picks the glyph for one suggestion.
func IconFor(s spec.Suggestion, nerd bool) string {
	table := iconEmoji
	if nerd {
		table = iconNerd
	}
	if s.Icon != nil {
		if typ, ok := figIconType(*s.Icon); ok {
			if g, has := figTypeEmoji[typ]; has && !nerd {
				return g
			}
		}
	}
	if g, ok := table[s.Type]; ok {
		return g
	}
	return table[spec.TypeArg]
}

func figIconType(icon string) (string, bool) {
	if !strings.HasPrefix(icon, "fig://icon") {
		return "", false
	}
	if i := strings.Index(icon, "type="); i >= 0 {
		return icon[i+len("type="):], true
	}
	return "", false
}

// w writes one string to an io.Writer (io.Writer has no WriteString).
func w(out io.Writer, s string) {
	_, _ = io.WriteString(out, s)
}

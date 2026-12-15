package render

import (
	"fmt"
	"hash/fnv"
	"io"
	"os"
	"strings"
	"unicode/utf8"

	"github.com/khoa-ld2804/wiseline/internal/spec"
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

// Icon slots for spec-defined fig://icon?type=<x> icons, 2 cells each:
// Nerd Font glyphs are 1 cell wide, so their slot ends in a space.
var figIconEmoji = map[string]string{
	"folder":  "📁",
	"file":    "📄",
	"option":  "🔗",
	"command": "📦",
	"string":  "💲",
}

var figIconNerd = map[string]string{
	"folder":  "\uf07b ",
	"file":    "\uf016 ",
	"option":  "\uf0e7 ",
	"command": "\uf489 ",
	"string":  "\uf49b ",
}

// IconFor returns the 2-cell icon slot of one suggestion: the icon its spec
// sets (an emoji such as the package box on npm packages, or a
// fig://icon?type= URL), "" when the spec sets none: wis invents no
// per-type icons. Image URLs and data: icons have no terminal form.
func IconFor(s spec.Suggestion, nerd bool) string {
	if s.Icon == nil {
		return ""
	}
	icon := *s.Icon
	if typ, ok := figIconType(icon); ok {
		if nerd {
			return figIconNerd[typ]
		}
		return figIconEmoji[typ]
	}
	if !isGlyph(icon) {
		return ""
	}
	// KEY: text-default emoji (U+1F6E0 hammer and wrench, U+2699 gear) draw
	// 1 cell or blank without the emoji presentation selector; on the
	// others it changes nothing.
	if utf8.RuneCountInString(icon) == 1 {
		icon += "\uFE0F"
	}
	return icon
}

// isGlyph: a short run of printable non-ASCII runes (an emoji, maybe with
// selectors or a ZWJ), never a URL, path, data: string or control code.
func isGlyph(s string) bool {
	if s == "" || utf8.RuneCountInString(s) > 4 {
		return false
	}
	for _, r := range s {
		if r < 0xA0 {
			return false
		}
	}
	return true
}

// hasIcons: the icon column shows only when some suggestion has an icon.
func hasIcons(s []spec.Suggestion, nerd bool) bool {
	for _, x := range s {
		if IconFor(x, nerd) != "" {
			return true
		}
	}
	return false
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

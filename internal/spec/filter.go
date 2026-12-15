package spec

import "strings"

// Matches reports whether candidate passes the strategy's filter for query.
//
// KEY: all matching is case-insensitive, flags included — typing -c surfaces
// both -C and -c as distinct options (upstream-verified behavior).
func Matches(strategy FilterStrategy, candidate, query string) bool {
	if query == "" {
		return true
	}
	switch strategy {
	case FilterFuzzy:
		// Upstream's "fuzzy" is really case-insensitive contains.
		return strings.Contains(lower(candidate), lower(query))
	default: // default | prefix
		return ciStartsWith(candidate, query)
	}
}

// ciStartsWith is a prefix match of the lowercased strings, compared as they
// are lowercased (handles chars whose lowercase form is longer).
func ciStartsWith(s, prefix string) bool {
	lowered := lower(s)
	p := lower(prefix)
	return strings.HasPrefix(lowered, p)
}

// PickPrimary chooses which of a candidate's names to show.
//
// KEY: with a partial typed, upstream picks the FIRST alias that prefix-
// matches (ls - with [-a, --attach] picks -a); with no partial (trailing
// space) it picks the LONGEST name ([-p, --paginate] → --paginate).
func PickPrimary(names []string, partial string) (string, bool) {
	if len(names) == 0 {
		return "", false
	}
	if partial == "" {
		longest := names[0]
		for _, n := range names[1:] {
			if len(n) > len(longest) {
				longest = n
			}
		}
		return longest, true
	}
	p := lower(partial)
	for _, n := range names {
		if strings.HasPrefix(lower(n), p) {
			return n, true
		}
	}
	return "", false
}

// NameEq compares an accepted token against a declared option name;
// `--opt=PLACEHOLDER` matches the bare `--opt` token the tokenizer emits.
func NameEq(a, b string) bool {
	if a == b {
		return true
	}
	ah, bh := optionNameHead(a), optionNameHead(b)
	return ah == bh || ah == strings.TrimSuffix(b, "=") || bh == strings.TrimSuffix(a, "=")
}

// CountAccepted counts how many times name appears among typed option tokens.
func CountAccepted(accepted []string, name string) int {
	n := 0
	for _, a := range accepted {
		if NameEq(a, name) {
			n++
		}
	}
	return n
}

// OptionSatisfied: has the option *named* `wanted` been supplied, under any
// of its aliases? exclusiveOn/dependsOn name options by one name but the
// user may have typed a different alias for the same option.
func OptionSatisfied(opts []*Opt, accepted []string, wanted string) bool {
	for _, a := range accepted {
		if NameEq(a, wanted) {
			return true
		}
	}
	var target *Opt
	for _, o := range opts {
		for _, n := range o.Names {
			if NameEq(n, wanted) {
				target = o
				break
			}
		}
		if target != nil {
			break
		}
	}
	if target == nil {
		return false
	}
	for _, n := range target.Names {
		for _, a := range accepted {
			if NameEq(a, n) {
				return true
			}
		}
	}
	return false
}

// CITail is the remainder of name after partial, matched case-insensitively.
// Filtering is case-insensitive, so the ghost must be too — git CH gets a
// checkout tail. Slices by chars, not bytes, so a case fold that changes
// byte length cannot split a char boundary.
func CITail(name, partial string) (string, bool) {
	n := len([]rune(partial))
	head := string([]rune(name)[:min(n, len([]rune(name)))])
	if len([]rune(head)) != n || lower(head) != lower(partial) {
		return "", false
	}
	tail := string([]rune(name)[n:])
	if tail == "" {
		return "", false
	}
	return tail, true
}

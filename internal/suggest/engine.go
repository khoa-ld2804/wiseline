// Package suggest maps a command line + cwd to a ranked suggestion list.
package suggest

import (
	"context"
	"hash/fnv"
	"slices"
	"strings"

	"github.com/natural-cupcake6472/wiseline/internal/gen"
	"github.com/natural-cupcake6472/wiseline/internal/history"
	"github.com/natural-cupcake6472/wiseline/internal/spec"
)

// maxSuggestionsPerRequest caps candidates sent to the UI per keystroke; a
// directory with a million entries would otherwise ship every one of them.
const maxSuggestionsPerRequest = 5000

// Completion is one full suggestion result.
type Completion struct {
	Suggestions         []spec.Suggestion
	ActiveToken         *spec.CommandToken
	ArgumentDescription *string
}

// Engine holds the context suggestions are computed against.
type Engine struct {
	Registry *spec.Registry
	History  *history.Store
	// Aliases maps alias name -> expansion (first word of the value).
	Aliases map[string]string
	// Offline suppresses the history template (upstream `complete` parity).
	Offline bool
	// Shell selects tokenizer flavor + case sensitivity.
	Shell history.Shell
}

// Completion computes suggestions for a command line.
//
// KEY: matching is case-insensitive everywhere, but the final sort puts
// EXACT-case prefix matches above higher-priority case-mismatched ones, so
// typing -l ranks -l above -L — the ghost is always the spelling you typed.
func (e *Engine) Completion(ctx context.Context, line, cwd string) Completion {
	var activeToken *spec.CommandToken
	var argumentDescription *string
	suggestions := e.suggestions(ctx, line, cwd, &activeToken, &argumentDescription)
	return Completion{Suggestions: suggestions, ActiveToken: activeToken, ArgumentDescription: argumentDescription}
}

// GhostTail is the ghost-text tail for the top suggestion (history fallback
// included), for UIs that only want the dim continuation.
func (e *Engine) GhostTail(line, cwd string) (string, bool) {
	if strings.TrimSpace(line) == "" {
		return "", false
	}
	c := e.Completion(context.Background(), line, cwd)
	partial := ""
	if c.ActiveToken != nil {
		partial = c.ActiveToken.Token
	} else if !endsWithWhitespace(line) {
		return e.historyTail(line)
	}
	if len(c.Suggestions) > 0 {
		name := c.Suggestions[0].Name
		if c.Suggestions[0].MatchName != "" {
			name = c.Suggestions[0].MatchName
		}
		if tail, ok := spec.CITail(name, partial); ok {
			return tail, true
		}
	}
	return e.historyTail(line)
}

func (e *Engine) historyTail(line string) (string, bool) {
	if e.Offline || strings.TrimSpace(line) == "" {
		return "", false
	}
	if !e.partialOpen(line) {
		return "", false
	}
	return e.History.BestTail(line)
}

// partialOpen: nothing is left to type for a complete last token.
func (e *Engine) partialOpen(line string) bool {
	toks := spec.ParseCommandFor(line, e.flavor())
	if len(toks) == 0 {
		return false
	}
	return !toks[len(toks)-1].Complete
}

func (e *Engine) suggestions(ctx context.Context, line, cwd string, activeToken **spec.CommandToken, argumentDescription **string) []spec.Suggestion {
	flavor := e.flavor()
	originalTokens := spec.ParseCommandFor(line, flavor)
	if len(originalTokens) > 0 && !originalTokens[len(originalTokens)-1].Complete {
		t := originalTokens[len(originalTokens)-1]
		*activeToken = &t
	}
	if len(originalTokens) == 0 {
		return nil
	}

	// First-word completion: exactly one token, no trailing space — the
	// user is still typing the command name. Aliases first (they win
	// dedup), alphabetical, priority 100, type Shortcut — then spec names.
	trailingSpace := endsWithWhitespace(line)
	if len(originalTokens) == 1 && !trailingSpace {
		cmd := originalTokens[0].Token
		var combined []spec.Suggestion
		var aliasNames []string
		for name := range e.Aliases {
			if strings.HasPrefix(strings.ToLower(name), strings.ToLower(cmd)) {
				aliasNames = append(aliasNames, name)
			}
		}
		slices.Sort(aliasNames)
		p100 := uint8(100)
		for _, name := range aliasNames {
			d := e.Aliases[name]
			combined = append(combined, spec.Suggestion{
				Name:        name,
				Description: &d,
				Type:        spec.TypeShortcut,
				Priority:    &p100,
			})
		}
		combined = append(combined, e.topLevelNameMatches(cmd)...)
		return dedupByName(combined)
	}

	tokens := originalTokens
	cmd := tokens[0].Token
	root := e.Registry.GetSpec(cmd)
	if root == nil {
		return nil
	}

	result := spec.ResolveWithRegistry(root, tokens, e.Registry, false)
	if result.ActivePartial != nil {
		*activeToken = result.ActivePartial
	}
	partial := ""
	if result.ActivePartial != nil {
		partial = result.ActivePartial.Token
	}

	var candidates []spec.Suggestion

	// Offer subcommands while the user is typing a name (or after a space),
	// but never while an option's argument is the active arg.
	completingOption := !trailingSpace && (strings.HasPrefix(partial, "-") || partialMatchesOption(&result, partial))
	completingName := !trailingSpace && !completingOption
	if result.FromOption || !completingOption || result.EndOfOptions {
		if result.ActiveArg != nil {
			if d := firstNonNil(result.ActiveArg.Description, result.ActiveArg.Name); d != nil {
				hint := *d
				*argumentDescription = &hint
			}
		}
	}

	if !result.FromOption && (trailingSpace || completingName) {
		for i := range result.Subcommand.Subcommands {
			s := &result.Subcommand.Subcommands[i]
			if s.Hidden {
				continue
			}
			name, ok := spec.PickPrimary(s.Names, partial)
			if !ok {
				continue
			}
			p := s.Priority
			if p == nil {
				v := uint8(50)
				p = &v
			}
			candidates = append(candidates, spec.Suggestion{
				Name:        name,
				AllNames:    s.Names,
				Description: s.Description,
				Type:        spec.TypeSubcommand,
				Priority:    p,
				DisplayName: s.DisplayName,
				Icon:        s.Icon,
				IsDangerous: s.IsDangerous,
				Deprecated:  s.Deprecated,
			})
		}
	}

	if !result.FromOption && (trailingSpace || completingOption) {
		for _, opt := range result.PersistentOptions {
			if opt.Hidden {
				continue
			}
			// repeat / exclusiveOn / dependsOn gates
			timesUsed := 0
			for _, n := range opt.Names {
				timesUsed += spec.CountAccepted(result.AcceptedOptionTokens, n)
			}
			if timesUsed >= opt.RepeatLimit() {
				continue
			}
			excluded := false
			for _, x := range opt.ExclusiveOn {
				if spec.OptionSatisfied(result.PersistentOptions, result.AcceptedOptionTokens, x) {
					excluded = true
					break
				}
			}
			if excluded {
				continue
			}
			missingDep := len(opt.DependsOn) > 0
			if missingDep {
				for _, d := range opt.DependsOn {
					if spec.OptionSatisfied(result.PersistentOptions, result.AcceptedOptionTokens, d) {
						missingDep = false
						break
					}
				}
			}
			if missingDep {
				continue
			}
			if result.PositionalArgsConsumed && result.Subcommand.ParserDirectives.OptionsMustPrecedeArguments {
				continue
			}
			name, ok := spec.PickPrimary(opt.Names, partial)
			if !ok {
				continue
			}
			p := opt.Priority
			if p == nil {
				v := uint8(45)
				p = &v
			}
			candidates = append(candidates, spec.Suggestion{
				Name:        name,
				AllNames:    opt.Names,
				Description: opt.Description,
				Type:        spec.TypeOption,
				Priority:    p,
				DisplayName: opt.DisplayName,
				Icon:        opt.Icon,
				Deprecated:  opt.Deprecated,
			})
		}
	}

	// Arg-driven suggestions.
	if result.ActiveArg != nil {
		typedToken := 0
		if result.ActivePartial != nil {
			typedToken = result.ActivePartial.TokenLength
		}
		beforeToken := len([]rune(line)) - min(len([]rune(line)), typedToken)
		// KEY: token context = (cwd, line before this token): keystrokes
		// within one token share it, so generators run once per token.
		h := fnv.New64a()
		h.Write([]byte(cwd))
		h.Write([]byte(byteLenOfRuneCount(line, beforeToken)))
		tokenContext := h.Sum64()

		var hist []string
		if !e.Offline {
			hist = e.History.Entries()
		}
		helpSubs := result.Subcommand.Subcommands
		if result.ParentSubcommand != nil {
			// help completes the PARENT's subcommands (git help <TAB>).
			helpSubs = result.ParentSubcommand.Subcommands
		}
		candidates = append(candidates, gen.SuggestionsForArg(
			ctx, result.ActiveArg, cwd, partial, hist, helpSubs, tokenContext)...)

		// isCommand arg with a partial: surface matching command names.
		if result.ActiveArg.IsCommand && partial != "" {
			p50 := uint8(50)
			for _, name := range e.Registry.Names() {
				if strings.HasPrefix(name, partial) && !strings.Contains(name, "/") {
					candidates = append(candidates, spec.Suggestion{Name: name, Type: spec.TypeSubcommand, Priority: &p50})
				}
			}
		}
	}

	// Filter by the effective strategy.
	strategy := result.Subcommand.FilterStrategy
	if result.ActiveArg != nil && result.ActiveArg.FilterStrategy != spec.FilterDefault {
		strategy = result.ActiveArg.FilterStrategy
	}
	_, pathBase := gen.SplitPathPrefix(partial)
	pathQuery := strings.ToLower(pathBase)
	candidates = slices.DeleteFunc(candidates, func(c spec.Suggestion) bool {
		if c.Name == "" {
			return true
		}
		// File/folder names match by case-insensitive SUBSTRING on the
		// basename (ls fil -> afile.txt), tolerating a dir prefix.
		if c.Type == spec.TypeFolder || c.Type == spec.TypeFile {
			_, base := gen.SplitPathPrefix(c.Name)
			return !strings.Contains(strings.ToLower(base), pathQuery)
		}
		name := c.Name
		if c.MatchName != "" {
			name = c.MatchName
		}
		return !spec.Matches(strategy, name, partial)
	})

	// Stable sort: exact-case prefix first, then priority descending.
	slices.SortStableFunc(candidates, func(a, b spec.Suggestion) int {
		ea := strings.HasPrefix(a.Name, partial)
		eb := strings.HasPrefix(b.Name, partial)
		if ea != eb {
			if eb {
				return 1
			}
			return -1
		}
		return cmpInt(int(priorityOf(b)), int(priorityOf(a)))
	})

	rankMatchingPaths(candidates, partial, pathQuery)
	return dedupByName(candidates)
}

// topLevelNameMatches: every registered command whose name starts with the
// partial, alphabetical (bundle keys are already sorted).
func (e *Engine) topLevelNameMatches(partial string) []spec.Suggestion {
	if partial == "" {
		return nil
	}
	partialLower := strings.ToLower(partial)
	var out []spec.Suggestion
	for _, name := range e.Registry.Names() {
		// Skip nested path-keys like aws/ec2: sub-spec load targets.
		if strings.Contains(name, "/") {
			continue
		}
		if !strings.HasPrefix(strings.ToLower(name), partialLower) {
			continue
		}
		root := e.Registry.RootMeta(name)
		if root == nil {
			continue
		}
		p := root.Priority
		if p == nil {
			v := uint8(40)
			p = &v
		}
		s := spec.Suggestion{
			Name:     name,
			AllNames: root.Names,
			Type:     spec.TypeSubcommand,
			Priority: p,
			Icon:     root.Icon,
		}
		// OUR ADDITION over upstream: usage-ranked history lifts the
		// commands you actually run to the top of first-word completion.
		if boost, ok := e.History.UsageBoost(name); ok {
			b := boost
			s.Priority = &b
		}
		out = append(out, s)
	}
	return out
}

// rankMatchingPaths reorders path slots within each (priority, prefix) group:
// exact basename match first, then prefix, then substring; shortest first.
func rankMatchingPaths(candidates []spec.Suggestion, partial, query string) {
	if query == "" {
		return
	}
	for i := 0; i < len(candidates); {
		j := i + 1
		for j < len(candidates) &&
			priorityOf(candidates[j]) == priorityOf(candidates[i]) &&
			strings.HasPrefix(candidates[j].Name, partial) == strings.HasPrefix(candidates[i].Name, partial) {
			j++
		}
		group := candidates[i:j]
		quality := func(c spec.Suggestion) int {
			if c.Type != spec.TypeFile && c.Type != spec.TypeFolder {
				return -1 // not a path slot: keep position
			}
			_, base := gen.SplitPathPrefix(c.Name)
			folded := strings.ToLower(base)
			switch {
			case folded == query:
				return 0
			case strings.HasPrefix(folded, query):
				return 1
			default:
				return 2
			}
		}
		slices.SortStableFunc(group, func(a, b spec.Suggestion) int {
			qa, qb := quality(a), quality(b)
			if qa != qb {
				switch {
				case qa < 0:
					return 1
				case qb < 0:
					return -1
				default:
					return cmpInt(qa, qb)
				}
			}
			if qa < 0 {
				return 0
			}
			return cmpInt(len([]rune(a.Name)), len([]rune(b.Name)))
		})
		i = j
	}
}

// dedupByName keeps the first occurrence of each name, capped.
func dedupByName(v []spec.Suggestion) []spec.Suggestion {
	seen := map[string]bool{}
	out := make([]spec.Suggestion, 0, min(len(v), maxSuggestionsPerRequest))
	for _, s := range v {
		if len(seen) >= maxSuggestionsPerRequest {
			break
		}
		if !seen[s.Name] {
			seen[s.Name] = true
			out = append(out, s)
		}
	}
	return out
}

func priorityOf(s spec.Suggestion) uint8 {
	if s.Priority != nil {
		return *s.Priority
	}
	return 50
}

func cmpInt(a, b int) int {
	switch {
	case a < b:
		return -1
	case a > b:
		return 1
	default:
		return 0
	}
}

func firstNonNil(a, b *string) *string {
	if a != nil {
		return a
	}
	return b
}

func endsWithWhitespace(s string) bool {
	return s != "" && (s[len(s)-1] == ' ' || s[len(s)-1] == '\t')
}

func byteLenOfRuneCount(s string, runeCount int) string {
	if runeCount >= len([]rune(s)) {
		return s
	}
	return string([]rune(s)[:runeCount])
}

func partialMatchesOption(result *spec.ResolveResult, partial string) bool {
	if partial == "" {
		return false
	}
	needle := strings.ToLower(partial)
	for _, opt := range result.PersistentOptions {
		for _, name := range opt.Names {
			if strings.HasPrefix(strings.ToLower(name), needle) {
				return true
			}
		}
	}
	return false
}

// flavor maps the shell to tokenizer rules.
func (e *Engine) flavor() spec.ShellFlavor {
	switch e.Shell {
	case history.Fish:
		return spec.FlavorFish
	case history.Pwsh, history.Powershell:
		return spec.FlavorPowerShell
	case history.Cmd:
		return spec.FlavorCmd
	default:
		return spec.FlavorPosix
	}
}

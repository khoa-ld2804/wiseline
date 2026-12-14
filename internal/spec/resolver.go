package spec

// Resolver — walks the spec tree for a tokenized line and reports the
// "active context": the subcommand the user is inside, the arg being filled,
// and the options in scope. Port of inshellisense's runtime.ts resolver.
//
// KEY: resolution is a loop over three transitions (Subcommand, Option, Arg)
// instead of recursion, so a pasted 8000-token line cannot overflow the stack.

import "strings"

// ResolveResult is everything the suggest engine needs.
type ResolveResult struct {
	Subcommand *Subcommand
	// ParentSubcommand is where Subcommand was reached from; the `help`
	// template completes the parent's subcommands.
	ParentSubcommand *Subcommand
	// ActiveArg is the arg the user is currently filling, if any.
	ActiveArg *Arg
	// CommandArgs: tokens following the resolved command/subcommand,
	// including the partial one.
	CommandArgs []CommandToken
	// PersistentOptions: subcommand options + all ancestors' persistent ones.
	PersistentOptions []*Opt
	// ArgsDepleted: no more positional args — fall back to name suggestions.
	ArgsDepleted bool
	// ActivePartial: the incomplete token being typed, if any.
	ActivePartial *CommandToken
	// FromOption: we got here via an option consuming its argument.
	FromOption bool
	// AcceptedOptionTokens: option tokens the user already typed.
	AcceptedOptionTokens []string
	// PositionalArgsConsumed: this subcommand consumed a positional arg.
	PositionalArgsConsumed bool
	// EndOfOptions: a bare `--` was seen; everything after is positional.
	EndOfOptions bool
}

// Registry is the interface the resolver needs (breaking the import cycle
// with the bundle loader).
type registryLookup interface {
	GetSpec(name string) *Subcommand
}

type resolveCtx struct {
	persistent             []*Opt
	acceptedOptions        []string
	positionalArgsConsumed bool
	registry               registryLookup
	endOfOptions           bool
	caseInsensitive        bool
	parent                 *Subcommand
	positionalArgs         []Arg
	commandArgs            []CommandToken
}

// Resolve walks the token stream against the spec (no registry: load_spec
// name references stay unresolved). tokens come from ParseCommand; the first
// token is the command name itself.
func Resolve(root *Subcommand, tokens []CommandToken) ResolveResult {
	return resolveWith(root, tokens, nil, false)
}

// ResolveWithRegistry enables load_spec: SpecPath lookups (aws/ec2 etc.).
func ResolveWithRegistry(root *Subcommand, tokens []CommandToken, reg registryLookup, caseInsensitive bool) ResolveResult {
	return resolveWith(root, tokens, reg, caseInsensitive)
}

func resolveWith(root *Subcommand, tokens []CommandToken, reg registryLookup, caseInsensitive bool) ResolveResult {
	rest := tokens
	if len(tokens) > 0 {
		rest = tokens[1:]
	}
	ctx := &resolveCtx{
		registry:        reg,
		caseInsensitive: caseInsensitive,
		positionalArgs:  root.Args,
		commandArgs:     rest,
	}
	return resolveLoop(&transition{kind: tSubcommand, tokens: rest, sub: root, ctx: ctx})
}

type transKind int

const (
	tSubcommand transKind = iota
	tOption
	tArg
	tFinished
)

type transition struct {
	kind          transKind
	tokens        []CommandToken
	args          []Arg
	opt           *Opt
	sub           *Subcommand
	ctx           *resolveCtx
	argsDepleted  bool
	fromOption    bool
	fromVariadic  bool
	activePartial *CommandToken
}

func resolveLoop(next *transition) ResolveResult {
	for next.kind != tFinished {
		switch next.kind {
		case tSubcommand:
			next = stepSubcommand(next)
		case tOption:
			next = stepOption(next)
		case tArg:
			next = stepArg(next)
		}
	}
	return finish(next)
}

// finish builds the terminal ResolveResult for "suggest at this level".
func finish(t *transition) ResolveResult {
	ctx, sub := t.ctx, t.sub
	var activeArg *Arg
	if len(t.args) > 0 {
		activeArg = &t.args[0]
	}
	return ResolveResult{
		Subcommand:             surface(ctx, sub),
		ParentSubcommand:       ctx.parent,
		CommandArgs:            ctx.commandArgs,
		ActiveArg:              activeArg,
		PersistentOptions:      visibleOptions(ctx, sub.Options),
		ArgsDepleted:           t.argsDepleted,
		ActivePartial:          t.activePartial,
		FromOption:             t.fromOption,
		AcceptedOptionTokens:   ctx.acceptedOptions,
		PositionalArgsConsumed: ctx.positionalArgsConsumed,
		EndOfOptions:           ctx.endOfOptions,
	}
}

// surface returns the spec whose NAME surface may be offered. After a bare
// `--` that is a nameless stand-in: no subcommands, no options.
func surface(ctx *resolveCtx, sub *Subcommand) *Subcommand {
	if ctx.endOfOptions {
		return positionalOnly
	}
	return sub
}

var (
	emptySubcommand = &Subcommand{}
	positionalOnly  = &Subcommand{Names: []string{""}}
)

func stepSubcommand(t *transition) *transition {
	tokens, sub, ctx := t.tokens, t.sub, t.ctx
	argsDepleted := t.argsDepleted || (len(sub.Args) > 0 && len(ctx.positionalArgs) == 0)

	if len(tokens) == 0 {
		return &transition{kind: tFinished, ctx: ctx, sub: sub, argsDepleted: argsDepleted, args: ctx.positionalArgs}
	}
	if !tokens[0].Complete {
		// The first token is incomplete — that's the active partial.
		return &transition{kind: tFinished, ctx: ctx, sub: sub, argsDepleted: argsDepleted,
			args: ctx.positionalArgs, activePartial: &tokens[0]}
	}

	active := &tokens[0]
	allOpts := appendOpts(ctx.persistent, sub.Options)

	// A bare, completed `--` ends option parsing.
	if isOptionToken(active, ctx) && active.Token == "--" && active.Complete {
		ctx.endOfOptions = true
		return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
	}

	if isOptionToken(active, ctx) {
		if opt := findOption(allOpts, active.Token, ctx.caseInsensitive); opt != nil {
			ctx.acceptedOptions = append(ctx.acceptedOptions, active.Token)
			return &transition{kind: tOption, tokens: tokens, opt: opt, sub: sub, ctx: ctx}
		}
		// `--opt<sep>value` where <sep> is not `=` (e.g. -D:name).
		if opt, _ := findSeparatedOption(allOpts, active.Token, ctx.caseInsensitive); opt != nil {
			ctx.acceptedOptions = append(ctx.acceptedOptions, opt.Names[0])
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
		}
		// Clustered short flags: -abc = -a -b -c.
		if cluster, attached, ok := expandShortCluster(allOpts, active.Token); ok {
			for _, o := range cluster {
				ctx.acceptedOptions = append(ctx.acceptedOptions, o.Names[0])
			}
			last := cluster[len(cluster)-1]
			if len(last.Args) > 0 && !attached {
				return &transition{kind: tArg, tokens: tokens[1:], args: last.Args, sub: sub, ctx: ctx, fromOption: true}
			}
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
		}
		// Unknown option: skip it, keep resolving the rest.
		return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx, argsDepleted: argsDepleted}
	}

	// Subcommand?
	if !ctx.endOfOptions {
		if next := findSubcommand(sub, active.Token, ctx.caseInsensitive); next != nil {
			inheritPersistent(ctx, sub)
			ctx.parent = sub
			resolved := maybeSubstitute(next, ctx)
			ctx.positionalArgs = resolved.Args
			ctx.commandArgs = tokens[1:]
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: resolved, ctx: ctx}
		}
	}

	// Positional arg?
	if len(ctx.positionalArgs) > 0 {
		return &transition{kind: tArg, tokens: tokens, args: ctx.positionalArgs, sub: sub, ctx: ctx}
	}

	// Unknown command word cannot be completed past.
	return &transition{kind: tFinished, sub: emptySubcommand, ctx: ctx, argsDepleted: true}
}

func stepOption(t *transition) *transition {
	tokens, opt, sub, ctx := t.tokens, t.opt, t.sub, t.ctx
	if len(opt.Args) > 0 {
		if opt.RequiresSeparator != nil && !tokens[0].Separated {
			if len(tokens) <= 1 {
				// `-i ` — upstream suppresses all suggestions.
				return &transition{kind: tFinished, sub: emptySubcommand, ctx: ctx, argsDepleted: true, fromOption: true}
			}
			// `-i val` — val belongs to the command, not this option.
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
		}
		return &transition{kind: tArg, tokens: tokens[1:], args: opt.Args, sub: sub, ctx: ctx, fromOption: true}
	}
	return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
}

func stepArg(t *transition) *transition {
	tokens, args, sub, ctx := t.tokens, t.args, t.sub, t.ctx
	fromOption, fromVariadic := t.fromOption, t.fromVariadic

	if len(args) == 0 {
		return &transition{kind: tSubcommand, tokens: tokens, sub: sub, ctx: ctx, argsDepleted: !fromOption}
	}
	if len(tokens) == 0 {
		return &transition{kind: tFinished, ctx: ctx, sub: sub, args: args, fromOption: fromOption}
	}

	// Required option values are whole shell words even when the parser split
	// a flag-looking value at `=`.
	requiredOptionValue := fromOption && !args[0].IsOptional && !fromVariadic
	active := &tokens[0]
	if requiredOptionValue && tokens[0].Unsplit != nil {
		wt := tokens[0].Unsplit.WholeToken()
		active = &wt
	}
	if !active.Complete {
		return &transition{kind: tFinished, ctx: ctx, sub: sub, args: args, fromOption: fromOption, activePartial: active}
	}

	allOpts := appendOpts(ctx.persistent, sub.Options)

	if !requiredOptionValue && isOptionToken(active, ctx) && active.Token == "--" {
		ctx.endOfOptions = true
		return &transition{kind: tArg, tokens: tokens[1:], args: args, sub: sub, ctx: ctx, fromOption: fromOption}
	}
	// KEY: an option token is an option wherever it appears — including after
	// a required positional (`grep foo -l`). Checking only while every
	// remaining arg was optional swallowed such flags as positional values.
	if !requiredOptionValue && isOptionToken(active, ctx) {
		if opt := findOption(allOpts, active.Token, ctx.caseInsensitive); opt != nil {
			ctx.acceptedOptions = append(ctx.acceptedOptions, active.Token)
			return &transition{kind: tOption, tokens: tokens, opt: opt, sub: sub, ctx: ctx}
		}
		if opt, _ := findSeparatedOption(allOpts, active.Token, ctx.caseInsensitive); opt != nil {
			ctx.acceptedOptions = append(ctx.acceptedOptions, opt.Names[0])
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
		}
		if cluster, attached, ok := expandShortCluster(allOpts, active.Token); ok {
			for _, o := range cluster {
				ctx.acceptedOptions = append(ctx.acceptedOptions, o.Names[0])
			}
			last := cluster[len(cluster)-1]
			if len(last.Args) > 0 && !attached {
				return &transition{kind: tArg, tokens: tokens[1:], args: last.Args, sub: sub, ctx: ctx, fromOption: true}
			}
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: sub, ctx: ctx}
		}
		if allOptional(args) {
			return &transition{kind: tFinished, ctx: ctx, sub: sub, args: args, fromOption: fromOption}
		}
		// Unknown dash-token with required args outstanding: consumed as a
		// positional value below (e.g. a grep pattern).
	}

	// All-optional args mean the user may be skipping to a subcommand.
	if allOptional(args) && !ctx.endOfOptions {
		if next := findSubcommand(sub, active.Token, ctx.caseInsensitive); next != nil {
			inheritPersistent(ctx, sub)
			ctx.parent = sub
			resolved := maybeSubstitute(next, ctx)
			ctx.positionalArgs = resolved.Args
			ctx.commandArgs = tokens[1:]
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: resolved, ctx: ctx}
		}
	}

	activeArg := &args[0]

	// isCommand arg: this token names another command (sudo ls, time ls).
	if activeArg.IsCommand && !ctx.endOfOptions && ctx.registry != nil {
		loaded := ctx.registry.GetSpec(active.Token)
		if loaded == nil && ctx.caseInsensitive {
			loaded = ctx.registry.GetSpec(lower(active.Token))
		}
		if loaded != nil {
			nested := &resolveCtx{
				registry:        ctx.registry,
				caseInsensitive: ctx.caseInsensitive,
				positionalArgs:  loaded.Args,
				commandArgs:     tokens[1:],
			}
			return &transition{kind: tSubcommand, tokens: tokens[1:], sub: loaded, ctx: nested}
		}
	}

	if activeArg.IsVariadic {
		if !fromOption {
			ctx.positionalArgsConsumed = true
		}
		return &transition{kind: tArg, tokens: tokens[1:], args: args, sub: sub, ctx: ctx, fromOption: fromOption, fromVariadic: true}
	}

	// Move to the next positional arg definition.
	if !fromOption {
		ctx.positionalArgsConsumed = true
		ctx.positionalArgs = args[1:]
	}
	return &transition{kind: tArg, tokens: tokens[1:], args: args[1:], sub: sub, ctx: ctx, fromOption: fromOption}
}

func inheritPersistent(ctx *resolveCtx, sub *Subcommand) {
	for i := range sub.Options {
		opt := &sub.Options[i]
		if opt.IsPersistent && !containsOpt(ctx.persistent, opt) {
			ctx.persistent = append(ctx.persistent, opt)
		}
	}
}

func containsOpt(opts []*Opt, o *Opt) bool {
	for _, x := range opts {
		if optNamesEqual(x, o) {
			return true
		}
	}
	return false
}

func optNamesEqual(a, b *Opt) bool {
	if len(a.Names) != len(b.Names) {
		return false
	}
	for i := range a.Names {
		if a.Names[i] != b.Names[i] {
			return false
		}
	}
	return true
}

func maybeSubstitute(sub *Subcommand, ctx *resolveCtx) *Subcommand {
	if sub.LoadSpec != nil && sub.LoadSpec.Kind == "spec_path" && ctx.registry != nil {
		if loaded := ctx.registry.GetSpec(sub.LoadSpec.Name); loaded != nil {
			return loaded
		}
	}
	if sub.LoadSpec != nil && sub.LoadSpec.Kind == "inline" && sub.LoadSpec.Spec != nil {
		return sub.LoadSpec.Spec
	}
	return sub
}

// isOptionToken reports whether a token is option-shaped. The tokenizer marks
// words after `--` raw without knowing whether an option consumed the `--` as
// its value; only the resolver knows when option parsing actually ended.
func isOptionToken(token *CommandToken, ctx *resolveCtx) bool {
	if ctx.endOfOptions {
		return false
	}
	return token.IsOption || (token.IsRaw && !token.IsQuoted && len(token.Token) > 0 && token.Token[0] == '-')
}

func findOption(opts []*Opt, token string, caseInsensitive bool) *Opt {
	for _, o := range opts {
		for _, n := range o.Names {
			if caseInsensitive {
				if lower(n) == lower(token) || lower(trimSuffix(n, "=")) == lower(token) {
					return o
				}
			} else if o.Matches(token) {
				return o
			}
		}
	}
	return nil
}

func findSubcommand(sub *Subcommand, token string, caseInsensitive bool) *Subcommand {
	for i := range sub.Subcommands {
		s := &sub.Subcommands[i]
		if caseInsensitive {
			for _, n := range s.Names {
				if lower(n) == lower(token) {
					return s
				}
			}
		} else if s.Matches(token) {
			return s
		}
	}
	return nil
}

// findSeparatedOption matches --opt<sep>value for a non-`=` requiresSeparator.
func findSeparatedOption(opts []*Opt, token string, caseInsensitive bool) (*Opt, string) {
	for _, o := range opts {
		if o.RequiresSeparator == nil {
			continue
		}
		sep := *o.RequiresSeparator
		if sep == "" || sep == "=" {
			continue // `=` is already split by the tokenizer
		}
		for _, name := range o.Names {
			prefix := name + sep
			matched := strings.HasPrefix(token, prefix)
			if caseInsensitive {
				matched = len(token) >= len(prefix) && lower(token[:len(prefix)]) == lower(prefix)
			}
			if matched && len(token) >= len(prefix) {
				return o, token[len(prefix):]
			}
		}
	}
	return nil, ""
}

// expandShortCluster expands -abc into -a -b -c when every letter names a
// known single-char flag. attached reports whether the final arg-taking
// flag's value was inside the token (-p2222): per POSIX, an arg-taking short
// flag consumes the rest of the token as its value.
func expandShortCluster(opts []*Opt, token string) ([]*Opt, bool, bool) {
	if !strings.HasPrefix(token, "-") {
		return nil, false, false
	}
	letters := token[1:]
	runes := []rune(letters)
	if len(runes) < 2 || letters[0] == '-' {
		return nil, false, false
	}
	count := len(runes)
	var cluster []*Opt
	for idx, ch := range runes {
		opt := findOption(opts, "-"+string(ch), false)
		if opt == nil {
			return nil, false, false
		}
		cluster = append(cluster, opt)
		if len(opt.Args) > 0 {
			return cluster, idx+1 != count, true
		}
	}
	return cluster, false, true
}

func visibleOptions(ctx *resolveCtx, local []Opt) []*Opt {
	if ctx.endOfOptions {
		return nil
	}
	// Persistent first; then local unless the same name list was merged.
	seen := map[*Opt]bool{}
	out := append([]*Opt{}, ctx.persistent...)
	for i := range local {
		o := &local[i]
		dup := false
		for _, p := range ctx.persistent {
			if optNamesEqual(p, o) {
				dup = true
				break
			}
		}
		if !dup && !seen[o] {
			seen[o] = true
			out = append(out, o)
		}
	}
	return out
}

func allOptional(args []Arg) bool {
	for i := range args {
		if !args[i].IsOptional {
			return false
		}
	}
	return true
}

// appendOpts merges persistent options (pointers) with a subcommand's own
// options (a slice of values, converted in place).
func appendOpts(persistent []*Opt, local []Opt) []*Opt {
	out := append([]*Opt{}, persistent...)
	for i := range local {
		out = append(out, &local[i])
	}
	return out
}

func lower(s string) string { return strings.ToLower(s) }

func trimSuffix(s, suf string) string { return strings.TrimSuffix(s, suf) }

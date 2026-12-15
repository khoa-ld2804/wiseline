// Package spec holds the Fig completion-spec data model, the bundle loader,
// the command-line tokenizer and the spec-tree resolver.
//
// KEY: the whole "knowledge" of wiseline lives here: ~1470 specs describing
// commands (`git`, `cargo`, `kubectl`...) as trees of subcommands, options and
// args. Everything else (suggest engine, renderer, PTY loop) is machinery that
// consumes this model.
package spec

import (
	"encoding/json"
	"fmt"
	"strings"
)

// Subcommand is one node of a spec tree. The root spec of a command and every
// nested subcommand use the same shape.
type Subcommand struct {
	Names              []string         `json:"names"`
	DisplayName        *string          `json:"display_name"`
	Description        *string          `json:"description"`
	Subcommands        []Subcommand     `json:"subcommands"`
	Options            []Opt            `json:"options"`
	Args               []Arg            `json:"args"`
	LoadSpec           *LoadSpec        `json:"load_spec"`
	FilterStrategy     FilterStrategy   `json:"filter_strategy"`
	RequiresSubcommand bool             `json:"requires_subcommand"`
	ParserDirectives   ParserDirectives `json:"parser_directives"`
	Priority           *uint8           `json:"priority"`
	Hidden             bool             `json:"hidden"`
	IsDangerous        bool             `json:"is_dangerous"`
	Deprecated         bool             `json:"deprecated"`
	Icon               *string          `json:"icon"`
}

// Opt is one option/flag of a subcommand.
type Opt struct {
	Names             []string   `json:"names"`
	DisplayName       *string    `json:"display_name"`
	Description       *string    `json:"description"`
	Args              []Arg      `json:"args"`
	IsPersistent      bool       `json:"is_persistent"`
	IsRequired        bool       `json:"is_required"`
	IsRepeatable      Repeatable `json:"is_repeatable"`
	RequiresSeparator *string    `json:"requires_separator"`
	ExclusiveOn       []string   `json:"exclusive_on"`
	DependsOn         []string   `json:"depends_on"`
	Priority          *uint8     `json:"priority"`
	Hidden            bool       `json:"hidden"`
	Deprecated        bool       `json:"deprecated"`
	Icon              *string    `json:"icon"`
}

// Arg is one positional (or option-value) argument slot.
type Arg struct {
	Name        *string      `json:"name"`
	Description *string      `json:"description"`
	Suggestions []Suggestion `json:"suggestions"`
	Generators  []Generator  `json:"generators"`
	Templates   []Template   `json:"templates"`

	IsVariadic                 bool `json:"is_variadic"`
	IsOptional                 bool `json:"is_optional"`
	IsCommand                  bool `json:"is_command"`
	IsScript                   bool `json:"is_script"`
	Debounce                   bool `json:"debounce"`
	OptionsCanBreakVariadicArg bool `json:"options_can_break_variadic_arg"`

	FilterStrategy FilterStrategy `json:"filter_strategy"`
	Default        *string        `json:"default"`
	LoadSpec       *LoadSpec      `json:"load_spec"`
}

// GeneratorKind enumerates the dynamic suggestion sources a spec can declare.
type GeneratorKind string

const (
	GenScript        GeneratorKind = "script"
	GenCustom        GeneratorKind = "custom"
	GenTemplate      GeneratorKind = "template"
	GenGlob          GeneratorKind = "glob"
	GenProjectFile   GeneratorKind = "project_file"
	GenZoxide        GeneratorKind = "zoxide"
	GenDockerImages  GeneratorKind = "docker_images"
	GenNpmRegistry   GeneratorKind = "npm_registry"
	GenNpmWorkspaces GeneratorKind = "npm_workspaces"
	GenLocalLogins   GeneratorKind = "local_login_names"
	GenNodeExecs     GeneratorKind = "node_executables"
	GenRustToolchain GeneratorKind = "rust_toolchains"
	GenFileExists    GeneratorKind = "file_exists_then"
)

// Generator is a dynamic suggestion source, tagged by kind (Go's answer to
// Rust's enum-with-payloads).
type Generator struct {
	Kind            GeneratorKind `json:"kind"`
	Script          *ScriptGen    `json:"-"`
	Template        Template      `json:"template"` // kind == "template"
	Pattern         string        `json:"pattern"`  // kind == "glob"
	ProjectReader   string        `json:"reader"`   // kind == "project_file"
	FnID            uint32        `json:"fn_id"`    // kind == "custom"
	Path            string        `json:"path"`     // kind == "file_exists_then"
	ContentContains *string       `json:"content_contains"`
	Subcommand      *Subcommand   `json:"subcommand"`
	Extensions      []string      `json:"extensions"` // kind == "template": restrict filepaths by extension
}

// ScriptGen is the payload of the "script" generator kind.
type ScriptGen struct {
	Input       ScriptInput `json:"input"`
	SplitOn     *string     `json:"split_on"`
	PostProcess PostProcess `json:"post_process"`
	TimeoutMs   uint32      `json:"timeout_ms"`
	Cache       *CacheSpec  `json:"cache"`
}

// ScriptInput is what a script generator runs.
type ScriptInput struct {
	Kind     string   `json:"kind"` // "shell" | "argv" | "fn_template"
	Script   string   `json:"script"`
	Argv     []string `json:"argv"`
	Template string   `json:"template"`
}

// PostProcessKind is a named structural transform over script output.
type PostProcessKind string

const (
	PPSplitLines         PostProcessKind = "split_lines"
	PPSplitLinesFiltered PostProcessKind = "split_lines_filtered"
	PPJsonParse          PostProcessKind = "json_parse"
	PPJsonPath           PostProcessKind = "json_path"
	PPGitBranches        PostProcessKind = "git_branches"
	PPKeyValueColon      PostProcessKind = "key_value_colon"
	PPTableColumn        PostProcessKind = "table_column"
	PPFirstTokenRest     PostProcessKind = "first_token_rest"
	PPGitBranchList      PostProcessKind = "git_branch_list"
)

// PostProcess transforms raw script output into suggestion names.
type PostProcess struct {
	Kind         PostProcessKind `json:"kind"` // "none" | "split" | "pattern" | "fn"
	Sep          string          `json:"sep"`
	SkipPrefixes []string        `json:"skip_prefixes"`
	Inner        *PostProcess    `json:"inner"` // kind == "pattern"
	Path         string          `json:"path"`  // kind == "json_path"
	Index        uint8           `json:"index"`
	FnID         uint32          `json:"fn_id"`
}

// Template is a built-in dynamic source (filepaths, folders, history, help).
type Template string

const (
	TmplFilepaths Template = "filepaths"
	TmplFolders   Template = "folders"
	TmplHistory   Template = "history"
	TmplHelp      Template = "help"
)

// FilterStrategy selects how candidates match the typed partial.
type FilterStrategy string

const (
	FilterDefault FilterStrategy = "default" // prefix, case-insensitive
	FilterPrefix  FilterStrategy = "prefix"
	FilterFuzzy   FilterStrategy = "fuzzy"
)

// ParserDirectives tweak how the resolver treats this subcommand's tokens.
type ParserDirectives struct {
	FlagsArePosixNoncompliant   bool     `json:"flags_are_posix_noncompliant"`
	OptionsMustPrecedeArguments bool     `json:"options_must_precede_arguments"`
	OptionArgSeparators         []string `json:"option_arg_separators"`
}

// CacheSpec controls generator output caching.
type CacheSpec struct {
	Strategy string  `json:"strategy"` // "max_age" | "stale_while_revalidate"
	TTLSecs  uint64  `json:"ttl_secs"`
	TTLMS    *uint64 `json:"ttl_ms"`
	ByDir    bool    `json:"by_dir"`
}

// LoadSpec lets a subcommand be a stub pointing at another spec.
type LoadSpec struct {
	Kind string      `json:"kind"` // "spec_path" | "inline" | "function"
	Name string      `json:"name"`
	Spec *Subcommand `json:"spec"`
	FnID uint32      `json:"fn_id"`
}

// Repeatable is `false`/`true` or a max repeat count.
type Repeatable struct {
	Bool bool
	N    uint16
	Set  bool
}

// Suggestion is one completable item shown to the user.
type Suggestion struct {
	Name        string         `json:"name"`
	AllNames    []string       `json:"all_names,omitempty"`
	DisplayName *string        `json:"display_name,omitempty"`
	InsertValue *string        `json:"insert_value,omitempty"`
	Description *string        `json:"description,omitempty"`
	Icon        *string        `json:"icon,omitempty"`
	Type        SuggestionType `json:"suggestion_type,omitempty"`
	Priority    *uint8         `json:"priority,omitempty"`
	IsDangerous bool           `json:"is_dangerous,omitempty"`
	Hidden      bool           `json:"hidden,omitempty"`
	Deprecated  bool           `json:"deprecated,omitempty"`

	// External marks data read at completion time (generator output), never
	// text a spec authored. Such names are quoted on insertion — a git ref
	// or a package.json script may contain `;` or `$(...)`.
	External bool `json:"-"`

	// MatchName is the typed spelling when the name itself is not it.
	MatchName string `json:"-"`
}

// SuggestionType classifies a suggestion for icons and ranking.
type SuggestionType string

const (
	TypeArg        SuggestionType = "arg"
	TypeFolder     SuggestionType = "folder"
	TypeFile       SuggestionType = "file"
	TypeSubcommand SuggestionType = "subcommand"
	TypeOption     SuggestionType = "option"
	TypeSpecial    SuggestionType = "special"
	TypeMixin      SuggestionType = "mixin"
	TypeShortcut   SuggestionType = "shortcut"
)

// ---- custom JSON handling for the string|array and object|array forms ----

// KEY: Fig specs historically allowed `name: "git"` or `names: ["git","R"]`,
// and `args: {...}` or `args: [{...},{...}]`. The bundle's canonical form is
// always the array, but we keep both accepted so hand-written user specs work.

func (s *Subcommand) UnmarshalJSON(data []byte) error {
	type plain Subcommand
	var p plain
	if err := json.Unmarshal(data, &p); err != nil {
		return err
	}
	if err := unmarshalNames(data, &p.Names, "names", "name"); err != nil {
		return err
	}
	if err := unmarshalArgs(data, &p.Args); err != nil {
		return err
	}
	*s = Subcommand(p)
	return nil
}

func (o *Opt) UnmarshalJSON(data []byte) error {
	type plain Opt
	var p plain
	if err := json.Unmarshal(data, &p); err != nil {
		return err
	}
	if err := unmarshalNames(data, &p.Names, "names", "name"); err != nil {
		return err
	}
	if err := unmarshalArgs(data, &p.Args); err != nil {
		return err
	}
	*o = Opt(p)
	return nil
}

func (a *Arg) UnmarshalJSON(data []byte) error {
	type plain Arg
	var p plain
	if err := json.Unmarshal(data, &p); err != nil {
		return err
	}
	*a = Arg(p)
	return nil
}

func (g *Generator) UnmarshalJSON(data []byte) error {
	var probe struct {
		Kind GeneratorKind `json:"kind"`
	}
	if err := json.Unmarshal(data, &probe); err != nil {
		return err
	}
	g.Kind = probe.Kind
	switch probe.Kind {
	case GenScript:
		g.Script = new(ScriptGen)
		return json.Unmarshal(data, g.Script)
	default:
		// All other kinds carry only simple fields; decode generically.
		type plain Generator
		var p plain
		if err := json.Unmarshal(data, &p); err != nil {
			return err
		}
		*g = Generator(p)
		return nil
	}
}

func (r *Repeatable) UnmarshalJSON(data []byte) error {
	var b bool
	if err := json.Unmarshal(data, &b); err == nil {
		r.Bool, r.Set = b, true
		return nil
	}
	var n uint16
	if err := json.Unmarshal(data, &n); err == nil {
		r.N, r.Set = n, true
		return nil
	}
	return fmt.Errorf("is_repeatable: expected bool or number")
}

// unmarshalNames decodes the `names` key accepting a bare string or an array.
func unmarshalNames(data []byte, dst *[]string, keys ...string) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	for _, key := range keys {
		v, ok := raw[key]
		if !ok {
			continue
		}
		var many []string
		if err := json.Unmarshal(v, &many); err == nil {
			*dst = many
			return nil
		}
		var one string
		if err := json.Unmarshal(v, &one); err == nil {
			*dst = []string{one}
			return nil
		}
		return fmt.Errorf("%s: expected string or string array", key)
	}
	return nil
}

// unmarshalArgs decodes the `args` key accepting one object or an array.
// KEY: the array must be tried FIRST — decoding `{...}` into a slice fails
// loudly, but decoding `[]` into a struct would silently produce one phantom
// empty arg.
func unmarshalArgs(data []byte, dst *[]Arg) error {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(data, &raw); err != nil {
		return err
	}
	v, ok := raw["args"]
	if !ok {
		return nil
	}
	var many []Arg
	if err := json.Unmarshal(v, &many); err == nil {
		*dst = many
		return nil
	}
	var one Arg
	if err := json.Unmarshal(v, &one); err == nil {
		*dst = []Arg{one}
		return nil
	}
	return fmt.Errorf("args: expected object or array")
}

// optionNameHead returns the option spelling before `=`, so the spec form
// `--opt=PLACEHOLDER` matches the bare `--opt` token the tokenizer emits for
// `--opt=value`. The full name is kept for display (Microsoft inshellisense
// shows the placeholder).
func optionNameHead(n string) string {
	if strings.HasPrefix(n, "-") {
		if head, _, ok := strings.Cut(n, "="); ok && head != "" {
			return head
		}
	}
	return n
}

// Name returns the primary (first) name of a subcommand.
func (s *Subcommand) Name() string {
	if len(s.Names) == 0 {
		return ""
	}
	return s.Names[0]
}

// Matches reports whether token names this subcommand.
func (s *Subcommand) Matches(token string) bool {
	for _, n := range s.Names {
		if n == token {
			return true
		}
	}
	return false
}

// Matches reports whether token names this option (`--opt` matches
// `--opt=PLACEHOLDER`).
func (o *Opt) Matches(token string) bool {
	for _, n := range o.Names {
		if n == token || optionNameHead(n) == token {
			return true
		}
	}
	return false
}

// RepeatLimit is how many times this option may appear on one line.
func (o *Opt) RepeatLimit() int {
	if !o.IsRepeatable.Set {
		return 1
	}
	if o.IsRepeatable.Bool {
		return int(^uint(0) >> 1) // max int
	}
	if o.IsRepeatable.N < 1 {
		return 1
	}
	return int(o.IsRepeatable.N)
}

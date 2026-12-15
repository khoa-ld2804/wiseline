// Package gen implements the dynamic suggestion sources: script generators,
// built-in templates (filepaths, folders, history, help), glob expansion and
// project-file readers.
package gen

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/khoa-ld2804/wiseline/internal/spec"
)

// MAX generator output accepted from one script (over the cap → discarded).
const maxGeneratorOutput = 4 << 20 // 4 MiB

// ----------------------------------------------------------------------------
// Token memo — keystrokes within one token share a context, so a generator
// runs once per token, not once per character.

type memoEntry struct {
	value     []spec.Suggestion
	createdAt time.Time
}

type memoContext struct {
	key     string
	entries map[string]memoEntry
	touched time.Time
}

const (
	memoMaxContexts = 4
	memoMaxEntries  = 32
	memoMaxAge      = 30 * time.Second
)

var (
	memoMu   sync.Mutex
	memoCtxs []*memoContext
)

// WithTokenContext memoizes one generator's output per token context:
// keystrokes within one token share (cwd, line-before-token), so a script
// runs once per token, not once per character.
func WithTokenContext(tokenCtx uint64, genID string, fn func() []spec.Suggestion) []spec.Suggestion {
	key := fmt.Sprintf("%x", tokenCtx)
	memoMu.Lock()
	now := time.Now()
	alive := memoCtxs[:0]
	for _, c := range memoCtxs {
		if now.Sub(c.touched) < memoMaxAge {
			alive = append(alive, c)
		}
	}
	memoCtxs = alive
	var mctx *memoContext
	for _, c := range memoCtxs {
		if c.key == key {
			mctx = c
		}
	}
	if mctx == nil {
		mctx = &memoContext{key: key, entries: map[string]memoEntry{}}
		memoCtxs = append(memoCtxs, mctx)
		for len(memoCtxs) > memoMaxContexts {
			memoCtxs = memoCtxs[1:]
		}
	}
	mctx.touched = now
	if e, ok := mctx.entries[genID]; ok && now.Sub(e.createdAt) < memoMaxAge {
		memoMu.Unlock()
		return e.value
	}
	memoMu.Unlock()

	out := fn()

	memoMu.Lock()
	if len(mctx.entries) < memoMaxEntries {
		mctx.entries[genID] = memoEntry{value: out, createdAt: now}
	}
	memoMu.Unlock()
	return out
}

// SplitPathPrefix splits a typed path into dir (separator KEPT) and base.
func SplitPathPrefix(prefix string) (dir, base string) {
	if prefix == "" {
		return "", ""
	}
	slash := strings.LastIndexAny(prefix, "/\\")
	if slash < 0 {
		return "", prefix
	}
	return prefix[:slash+1], prefix[slash+1:]
}

// SuggestionsForArg assembles every suggestion source declared by an arg.
func SuggestionsForArg(
	ctx context.Context,
	arg *spec.Arg,
	cwd string,
	partial string,
	history []string, // in-memory snapshot; nil = offline
	helpSubcommands []spec.Subcommand,
	tokenCtx uint64,
) []spec.Suggestion {
	var out []spec.Suggestion
	out = append(out, arg.Suggestions...)

	// templates field: plain strings, never adds ".."
	for _, tmpl := range arg.Templates {
		out = append(out, TemplateSuggestions(tmpl, cwd, partial, history, helpSubcommands, false)...)
	}

	for i := range arg.Generators {
		g := &arg.Generators[i]
		var got []spec.Suggestion
		switch g.Kind {
		case spec.GenScript:
			got = WithTokenContext(tokenCtx, fmt.Sprintf("%p", g.Script), func() []spec.Suggestion {
				return runScriptGen(ctx, g.Script, cwd)
			})
		case spec.GenTemplate:
			// generator form of a template: folders adds ".."
			got = TemplateSuggestionsExt(g.Template, cwd, partial, history, helpSubcommands, true, g.Extensions)
		case spec.GenGlob:
			got = runGlob(ctx, g.Pattern, cwd)
		case spec.GenFileExists:
			got = fileExistsThen(g, cwd)
		case spec.GenProjectFile:
			got = projectFile(g.ProjectReader, cwd)
		default:
			// zoxide, docker_images, npm_* … curated-only for now
			got = nil
		}
		out = append(out, got...)
	}
	return out
}

// TemplateSuggestions produces one template's suggestions. viaGenerator is
// true when the template came from arg.Generators (only then folders adds
// `..`, matching upstream's two call sites).
func TemplateSuggestions(
	tmpl spec.Template,
	cwd, partial string,
	history []string,
	helpSubcommands []spec.Subcommand,
	viaGenerator bool,
) []spec.Suggestion {
	return TemplateSuggestionsExt(tmpl, cwd, partial, history, helpSubcommands, viaGenerator, nil)
}

// TemplateSuggestionsExt is TemplateSuggestions plus the generator-level
// extension filter (Fig's filepaths({extensions}) generator, e.g. node's
// js/mjs/cjs script args).
func TemplateSuggestionsExt(
	tmpl spec.Template,
	cwd, partial string,
	history []string,
	helpSubcommands []spec.Subcommand,
	viaGenerator bool,
	extensions []string,
) []spec.Suggestion {
	switch tmpl {
	case spec.TmplFilepaths:
		if len(extensions) > 0 {
			return listExtensionFilepaths(cwd, partial, extensions)
		}
		return listPaths(cwd, partial, false, false)
	case spec.TmplFolders:
		out := listPaths(cwd, partial, true, viaGenerator)
		return out
	case spec.TmplHistory:
		if history == nil {
			return nil // offline: no live session history
		}
		out := make([]spec.Suggestion, 0, len(history))
		for _, h := range history {
			p := uint8(55)
			out = append(out, spec.Suggestion{Name: h, Type: spec.TypeArg, Priority: &p})
		}
		return out
	case spec.TmplHelp:
		out := make([]spec.Suggestion, 0, len(helpSubcommands))
		for i := range helpSubcommands {
			s := &helpSubcommands[i]
			if s.Hidden || len(s.Names) == 0 {
				continue
			}
			p := s.Priority
			if p == nil {
				v := uint8(50)
				p = &v
			}
			out = append(out, spec.Suggestion{
				Name:        s.Names[0],
				AllNames:    s.Names,
				Description: s.Description,
				Type:        spec.TypeSubcommand,
				Priority:    p,
				Icon:        s.Icon,
				Deprecated:  s.Deprecated,
			})
		}
		return out
	}
	return nil
}

// listPaths walks cwd (or the typed dir prefix) and returns file/folder
// suggestions matched by case-insensitive SUBSTRING on the basename —
// upstream-verified: `ls fil` shows `afile.txt`.
func listPaths(cwd, prefix string, dirsOnly, addParent bool) []spec.Suggestion {
	dir, base := SplitPathPrefix(prefix)
	baseLower := strings.ToLower(base)

	target := cwd
	if dir != "" {
		target = expandTilde(dir)
		if !filepath.IsAbs(target) {
			target = filepath.Join(cwd, target)
		}
	}

	entries, err := os.ReadDir(target)
	if err != nil {
		return nil
	}
	type row struct {
		name  string
		isDir bool
	}
	var visible, hidden []row
	for _, e := range entries {
		name := e.Name()
		isDir := e.IsDir()
		if e.Type()&os.ModeSymlink != 0 {
			if st, err := os.Stat(filepath.Join(target, name)); err == nil {
				isDir = st.IsDir()
			}
		}
		if dirsOnly && !isDir {
			continue
		}
		if !strings.Contains(strings.ToLower(name), baseLower) {
			continue
		}
		full := dir + name // dir prefix retained; no trailing slash on dirs
		r := row{name: full, isDir: isDir}
		if strings.HasPrefix(name, ".") && name != "." && name != ".." {
			hidden = append(hidden, r)
		} else {
			visible = append(visible, r)
		}
	}
	sortRows := func(rs []row) {
		sort.Slice(rs, func(i, j int) bool { return rs[i].name < rs[j].name })
	}
	// dotfiles first, alphabetical within each group
	sortRows(hidden)
	sortRows(visible)
	p55 := uint8(55)
	out := make([]spec.Suggestion, 0, len(visible)+len(hidden)+1)
	appendRows := func(rs []row) {
		for _, r := range rs {
			typ := spec.TypeFile
			if r.isDir {
				typ = spec.TypeFolder
			}
			out = append(out, spec.Suggestion{Name: r.name, Type: typ, Priority: &p55, External: true})
		}
	}
	appendRows(visible)
	appendRows(hidden)

	if addParent && dir == "" {
		// ".." sorts last (priority 50) and only when it matches the needle
		if strings.Contains("..", baseLower) {
			p50 := uint8(50)
			out = append(out, spec.Suggestion{Name: "..", Type: spec.TypeFolder, Priority: &p50, External: true})
		}
	}
	return out
}

// listExtensionFilepaths mirrors Fig's filepaths generator with extensions:
// matching files first (visible, hidden), then folders (visible, hidden),
// then ".."; files 76 / folders 60 matches Microsoft inshellisense.
func listExtensionFilepaths(cwd, prefix string, extensions []string) []spec.Suggestion {
	dir, base := SplitPathPrefix(prefix)
	baseLower := strings.ToLower(base)

	target := cwd
	if dir != "" {
		target = expandTilde(dir)
		if !filepath.IsAbs(target) {
			target = filepath.Join(cwd, target)
		}
	}

	entries, err := os.ReadDir(target)
	if err != nil {
		return nil
	}
	type row struct {
		name  string
		isDir bool
	}
	var fileVisible, fileHidden, dirVisible, dirHidden []row
	extOK := func(name string) bool {
		for _, ext := range extensions {
			if strings.HasSuffix(name, "."+ext) {
				return true
			}
		}
		return false
	}
	for _, e := range entries {
		name := e.Name()
		isDir := e.IsDir()
		if e.Type()&os.ModeSymlink != 0 {
			if st, err := os.Stat(filepath.Join(target, name)); err == nil {
				isDir = st.IsDir()
			}
		}
		if !isDir && !extOK(name) {
			continue
		}
		// Fig's filepaths generator matches by case-insensitive prefix and
		// hides dotfiles unless the typed basename starts with "." (or is empty).
		if !strings.HasPrefix(strings.ToLower(name), baseLower) {
			continue
		}
		hidden := strings.HasPrefix(name, ".") && name != "." && name != ".."
		if hidden && base != "" && !strings.HasPrefix(base, ".") {
			continue
		}
		r := row{name: dir + name, isDir: isDir}
		switch {
		case isDir && hidden:
			dirHidden = append(dirHidden, r)
		case isDir:
			dirVisible = append(dirVisible, r)
		case hidden:
			fileHidden = append(fileHidden, r)
		default:
			fileVisible = append(fileVisible, r)
		}
	}
	sortRows := func(rs []row) {
		sort.Slice(rs, func(i, j int) bool { return rs[i].name < rs[j].name })
	}
	sortRows(fileVisible)
	sortRows(fileHidden)
	sortRows(dirVisible)
	sortRows(dirHidden)

	pFile := uint8(76)
	pDir := uint8(60)
	out := make([]spec.Suggestion, 0, len(fileVisible)+len(fileHidden)+len(dirVisible)+len(dirHidden)+1)
	appendRows := func(rs []row, p *uint8) {
		for _, r := range rs {
			typ := spec.TypeFile
			if r.isDir {
				typ = spec.TypeFolder
			}
			out = append(out, spec.Suggestion{Name: r.name, Type: typ, Priority: p, External: true})
		}
	}
	appendRows(fileVisible, &pFile)
	appendRows(fileHidden, &pFile)
	appendRows(dirVisible, &pDir)
	appendRows(dirHidden, &pDir)

	if dir == "" && strings.Contains("..", baseLower) {
		out = append(out, spec.Suggestion{Name: "..", Type: spec.TypeFolder, Priority: &pDir, External: true})
	}
	return out
}

func expandTilde(p string) string {
	if p == "~" || strings.HasPrefix(p, "~/") {
		home, err := os.UserHomeDir()
		if err == nil {
			return filepath.Join(home, strings.TrimPrefix(strings.TrimPrefix(p, "~"), "/"))
		}
	}
	return p
}

// ----------------------------------------------------------------------------
// Script generators

func runScriptGen(ctx context.Context, s *spec.ScriptGen, cwd string) []spec.Suggestion {
	if s == nil {
		return nil
	}
	timeout := time.Duration(max(1, int(scriptTimeoutMS(s)))) * time.Millisecond
	var raw []byte
	switch s.Input.Kind {
	case "shell":
		raw = runCommand(ctx, []string{"sh", "-c", s.Input.Script}, cwd, timeout)
	case "argv":
		// KEY: argv generators must never be re-serialized through a shell —
		// literal `*`/`$X` semantics depend on it.
		raw = runCommand(ctx, s.Input.Argv, cwd, timeout)
	case "fn_template":
		raw = runCommand(ctx, []string{"sh", "-c", s.Input.Template}, cwd, timeout)
	default:
		return nil
	}
	if raw == nil {
		return nil
	}
	sep := "\n"
	if s.SplitOn != nil {
		sep = *s.SplitOn
	}
	if s.PostProcess.Kind == "split" {
		sep = s.PostProcess.Sep // split overrides split_on
	}
	lines := strings.Split(strings.ReplaceAll(string(raw), "\r\n", "\n"), sep)
	return applyPostProcess(lines, s.PostProcess)
}

// runCommand execs argv with a hard timeout and a 4 MiB output cap; the
// whole process tree is killed on timeout so backgrounded grandchildren
// cannot hold the pipe.
//
// KEY: without the tree kill + WaitDelay, `sh -c 'sleep 15 & sleep 15'`
// with a 500 ms timeout blocked for 15 s: Wait() waits for stdout EOF, and
// the orphaned grandchild still held the pipe.
func runCommand(ctx context.Context, argv []string, cwd string, timeout time.Duration) []byte {
	if len(argv) == 0 {
		return nil
	}
	if cwd == "" {
		cwd = "."
	}
	cctx, cancel := context.WithTimeout(ctx, timeout)
	defer cancel()
	cmd := exec.CommandContext(cctx, argv[0], argv[1:]...)
	cmd.Dir = cwd
	cmd.Stdin = nil
	var stdout bytes.Buffer
	cmd.Stdout = &stdout
	cmd.WaitDelay = 500 * time.Millisecond // stop waiting on pipes a survivor still holds
	afterStart, release := prepareTree(cmd)
	defer release()
	if err := cmd.Start(); err != nil {
		return nil
	}
	afterStart()
	if err := cmd.Wait(); err != nil || cctx.Err() != nil {
		return nil
	}
	out := stdout.Bytes()
	if len(out) > maxGeneratorOutput {
		return nil // over the cap: discard entirely
	}
	return out
}

// scriptTimeoutMS returns the generator timeout (default 5 s).
func scriptTimeoutMS(s *spec.ScriptGen) uint32 {
	if s.TimeoutMs == 0 {
		return 5000
	}
	return s.TimeoutMs
}

// applyPostProcess turns raw script lines into suggestions.
func applyPostProcess(lines []string, post spec.PostProcess) []spec.Suggestion {
	kind := post.Kind
	if kind == "pattern" && post.Inner != nil {
		return applyPostProcessKind(lines, *post.Inner)
	}
	// none | split: each line trimmed, leading "* " (git current marker)
	// stripped, empties dropped.
	p60 := uint8(60)
	out := make([]spec.Suggestion, 0, len(lines))
	for _, l := range lines {
		name := cleanRawLine(l)
		if name == "" {
			continue
		}
		out = append(out, spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p60, External: true})
	}
	return out
}

func cleanRawLine(l string) string {
	l = strings.TrimSpace(l)
	if strings.HasPrefix(l, "* ") {
		l = strings.TrimSpace(strings.TrimPrefix(l, "* "))
	}
	return strings.TrimSpace(l)
}

func applyPostProcessKind(lines []string, inner spec.PostProcess) []spec.Suggestion {
	p60 := uint8(60)
	out := make([]spec.Suggestion, 0, len(lines))
	switch inner.Kind {
	case spec.PPSplitLines:
		for _, l := range lines {
			if l != "" {
				out = append(out, spec.Suggestion{Name: l, Type: spec.TypeArg, Priority: &p60, External: true})
			}
		}
	case spec.PPSplitLinesFiltered:
		for _, l := range lines {
			skip := false
			for _, p := range inner.SkipPrefixes {
				if strings.HasPrefix(l, p) {
					skip = true
					break
				}
			}
			if !skip && l != "" {
				out = append(out, spec.Suggestion{Name: l, Type: spec.TypeArg, Priority: &p60, External: true})
			}
		}
	case spec.PPJsonParse, spec.PPJsonPath:
		doc := strings.Join(lines, "\n")
		var node any
		if err := json.Unmarshal([]byte(doc), &node); err != nil {
			return nil
		}
		if inner.Kind == spec.PPJsonPath {
			node = selectJSONPath(node, inner.Path)
		}
		return suggestionsFromJSON(node)
	case spec.PPGitBranches:
		for _, l := range lines {
			name := strings.TrimSpace(strings.TrimPrefix(strings.TrimSpace(l), "*"))
			name = strings.TrimSpace(name)
			if name == "" || name == "HEAD" {
				continue
			}
			name = strings.TrimPrefix(name, "remotes/")
			out = append(out, spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p60, External: true})
		}
	case spec.PPKeyValueColon:
		for _, l := range lines {
			k, v, ok := strings.Cut(l, ":")
			if !ok {
				continue
			}
			s := spec.Suggestion{Name: strings.TrimSpace(k), Type: spec.TypeArg, Priority: &p60, External: true}
			if strings.TrimSpace(v) != "" {
				d := strings.TrimSpace(v)
				s.Description = &d
			}
			out = append(out, s)
		}
	case spec.PPGitBranchList:
		p100, p75 := uint8(100), uint8(75)
		for _, l := range lines {
			current := strings.HasPrefix(strings.TrimSpace(l), "*")
			name := cleanRawLine(l)
			if name == "" || strings.HasPrefix(name, "-> ") || strings.HasPrefix(name, "(HEAD ") {
				continue
			}
			p := p75
			if current {
				p = p100
			}
			out = append(out, spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p, External: true})
		}
	case spec.PPFirstTokenRest:
		for _, l := range lines {
			l = strings.TrimSpace(l)
			if l == "" {
				continue
			}
			name, rest, _ := strings.Cut(l, " ")
			s := spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p60, External: true}
			if strings.TrimSpace(rest) != "" {
				d := strings.TrimSpace(rest)
				s.Description = &d
			}
			out = append(out, s)
		}
	case spec.PPTableColumn:
		for _, l := range lines {
			parts := strings.Fields(l)
			if len(parts) <= int(inner.Index) {
				continue
			}
			out = append(out, spec.Suggestion{Name: parts[inner.Index], Type: spec.TypeArg, Priority: &p60, External: true})
		}
	}
	return out
}

func selectJSONPath(node any, path string) any {
	if path == "" {
		return node
	}
	if !strings.HasPrefix(path, "/") {
		path = "/" + strings.ReplaceAll(path, ".", "/")
	}
	cur := node
	for _, seg := range strings.Split(strings.TrimPrefix(path, "/"), "/") {
		m, ok := cur.(map[string]any)
		if !ok {
			return nil
		}
		cur, ok = m[seg]
		if !ok {
			return nil
		}
	}
	return cur
}

// suggestionsFromJSON walks a parsed document: arrays of strings or objects
// with name/description, single objects, and {"packages": [...]} shapes.
func suggestionsFromJSON(node any) []spec.Suggestion {
	p60 := uint8(60)
	var walk func(n any, out *[]spec.Suggestion)
	walk = func(n any, out *[]spec.Suggestion) {
		switch v := n.(type) {
		case []any:
			for _, item := range v {
				switch it := item.(type) {
				case string:
					if it != "" {
						*out = append(*out, spec.Suggestion{Name: it, Type: spec.TypeArg, Priority: &p60, External: true})
					}
				case map[string]any:
					name, _ := it["name"].(string)
					if name == "" {
						continue
					}
					s := spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p60, External: true}
					if d, ok := it["description"].(string); ok && d != "" {
						s.Description = &d
					}
					*out = append(*out, s)
				}
			}
		case map[string]any:
			if _, ok := v["packages"]; ok {
				walk(v["packages"], out)
				return
			}
			if name, ok := v["name"].(string); ok {
				s := spec.Suggestion{Name: name, Type: spec.TypeArg, Priority: &p60, External: true}
				if d, ok := v["description"].(string); ok && d != "" {
					s.Description = &d
				}
				*out = append(*out, s)
			}
		}
	}
	var out []spec.Suggestion
	walk(node, &out)
	return out
}

// ----------------------------------------------------------------------------
// glob / file_exists_then / project files

func runGlob(ctx context.Context, pattern, cwd string) []spec.Suggestion {
	if pattern == "" {
		return nil
	}
	raw := runCommand(ctx, []string{"sh", "-c", "ls -d " + pattern + " 2>/dev/null"}, cwd, 5*time.Second)
	if raw == nil {
		return nil
	}
	p60 := uint8(60)
	var out []spec.Suggestion
	for _, l := range strings.Split(string(raw), "\n") {
		if l != "" {
			out = append(out, spec.Suggestion{Name: l, Type: spec.TypeFile, Priority: &p60, External: true})
		}
	}
	return out
}

func fileExistsThen(g *spec.Generator, cwd string) []spec.Suggestion {
	if g.Subcommand == nil {
		return nil
	}
	path := filepath.Join(cwd, g.Path)
	st, err := os.Stat(path)
	if err != nil || st.IsDir() {
		return nil
	}
	if g.ContentContains != nil {
		data, err := os.ReadFile(path)
		if err != nil {
			return nil
		}
		if len(data) > 256<<10 {
			data = data[:256<<10]
		}
		if !strings.Contains(string(data), *g.ContentContains) {
			return nil
		}
	}
	p60 := uint8(60)
	var out []spec.Suggestion
	for _, name := range g.Subcommand.Names {
		s := spec.Suggestion{Name: name, Description: g.Subcommand.Description, Type: spec.TypeSubcommand, Priority: &p60}
		out = append(out, s)
	}
	return out
}

func projectFile(reader, cwd string) []spec.Suggestion {
	switch reader {
	case "package_json_scripts":
		return packageJSONScripts(cwd)
	case "node_modules_binaries":
		return nodeModulesBinaries(cwd)
	case "cargo_workspace_members":
		return cargoWorkspaceMembers(cwd)
	default:
		return nil
	}
}

func packageJSONScripts(cwd string) []spec.Suggestion {
	data, err := os.ReadFile(filepath.Join(cwd, "package.json"))
	if err != nil {
		return nil
	}
	var pkg struct {
		Scripts map[string]string `json:"scripts"`
	}
	if err := json.Unmarshal(data, &pkg); err != nil {
		return nil
	}
	p70 := uint8(70)
	names := make([]string, 0, len(pkg.Scripts))
	for k := range pkg.Scripts {
		names = append(names, k)
	}
	sort.Strings(names)
	out := make([]spec.Suggestion, 0, len(names))
	for _, n := range names {
		s := spec.Suggestion{Name: n, Type: spec.TypeArg, Priority: &p70}
		d := pkg.Scripts[n]
		s.Description = &d
		out = append(out, s)
	}
	return out
}

func nodeModulesBinaries(cwd string) []spec.Suggestion {
	dir := cwd
	for {
		bin := filepath.Join(dir, "node_modules", ".bin")
		if st, err := os.Stat(bin); err == nil && st.IsDir() {
			entries, err := os.ReadDir(bin)
			if err != nil {
				return nil
			}
			p65 := uint8(65)
			var out []spec.Suggestion
			for _, e := range entries {
				if e.Name() == "." || e.Name() == ".." {
					continue
				}
				d := "Run " + e.Name() + " from node_modules"
				out = append(out, spec.Suggestion{Name: e.Name(), Description: &d, Type: spec.TypeSubcommand, Priority: &p65})
			}
			return out
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return nil
		}
		dir = parent
	}
}

func cargoWorkspaceMembers(cwd string) []spec.Suggestion {
	// walk up to the workspace root
	dir := cwd
	for {
		data, err := os.ReadFile(filepath.Join(dir, "Cargo.toml"))
		if err == nil {
			if members := parseCargoMembers(string(data)); members != nil {
				p60 := uint8(60)
				out := make([]spec.Suggestion, 0, len(members))
				for _, m := range members {
					out = append(out, spec.Suggestion{Name: m, Type: spec.TypeArg, Priority: &p60})
				}
				return out
			}
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return nil
		}
		dir = parent
	}
}

func parseCargoMembers(toml string) []string {
	section := extractTomlTable(toml, "workspace")
	if section == "" {
		return nil
	}
	members := extractTomlStringArray(extractTomlTable(section, "members"))
	return members
}

// extractTomlTable returns the body of `[name]` / `[a.b]` sections (first
// occurrence, until the next table header). Deliberately tiny: Cargo.toml
// only needs [workspace.members] here.
func extractTomlTable(toml, name string) string {
	lines := strings.Split(toml, "\n")
	var out []string
	in := false
	for _, l := range lines {
		trimmed := strings.TrimSpace(l)
		if strings.HasPrefix(trimmed, "[") {
			if in {
				break
			}
			header := strings.Trim(trimmed, "[] \t")
			if header == name {
				in = true
			}
			continue
		}
		if in {
			out = append(out, l)
		}
	}
	return strings.Join(out, "\n")
}

// extractTomlStringArray pulls the strings out of a `members = [...]` value.
func extractTomlStringArray(section string) []string {
	for _, l := range strings.Split(section, "\n") {
		if key, value, ok := strings.Cut(strings.TrimSpace(l), "="); !ok {
			continue
		} else if strings.TrimSpace(key) != "members" {
			continue
		} else {
			value = strings.TrimSpace(value)
			if strings.HasPrefix(value, "[") {
				value = strings.TrimSuffix(value, "]")
			}
			var out []string
			for _, part := range strings.Split(value, ",") {
				part = strings.TrimSpace(part)
				part = strings.Trim(part, "\"'")
				if part != "" {
					out = append(out, part)
				}
			}
			return out
		}
	}
	return nil
}

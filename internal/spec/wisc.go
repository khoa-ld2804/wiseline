package spec

// wisc.go — the WISC1 compact corpus loader, replacing the ISHBNDL1 zstd
// bundle on the runtime path (see bundle.go for the format it retired).
//
// KEY (the "24 MB" fix, ported from the Zig design in wisc.zig): every spec
// is its own tiny zlib (flate) blob plus a hand-decoded binary record.
// Serving one spec costs its own decompression (~50 KB zlib stream) and the
// spec's bytes — no 8 MiB zstd frame, no JSON parser, no cross-spec cost.
// The corpus is embedded; the OS demand-pages only the pages a lookup touches.
//
// The field order below mirrors the Zig encoder/decoder pair exactly —
// any drift is silent data corruption.

import (
	"bytes"
	"compress/zlib"
	_ "embed"
	"encoding/binary"
	"fmt"
	"io"
	"slices"
	"sync"
)

// The corpus rides in the data section: embedding into a []byte variable
// keeps the bytes in the binary's read-only data, so the OS demand-pages
// only the pages a lookup touches. (An embed.FS ReadFile would copy all
// 7.6 MB onto the heap at startup — the very cost this format removes.)
//
//go:embed corpus/wisc.bin
var wiscCorpus []byte

const wiscMagic = "WISC1"
const wiscVersion = 1

// wiscEntry is one index record: a name pointing at a zlib blob.
// isPrimary marks the spec's real name; alias entries point at the same
// blob as their primary.
type wiscEntry struct {
	name      string
	blobOff   uint32
	blobLen   uint32
	isPrimary bool
}

// WiscRegistry is the runtime spec registry over the embedded WISC1 corpus:
// name -> blob range, decoded on first GetSpec and cached.
type WiscRegistry struct {
	mu     sync.RWMutex
	corpus []byte
	// name -> entry; primary and alias names both map to the same blob.
	entries map[string]wiscEntry
	// primary names only, sorted — first-word completion iterates these.
	primaries []string
	// alias -> primary name.
	primaryOf map[string]string
	// primary -> all names sharing its blob, so RootMeta can list aliases
	// without decoding anything.
	rootNames map[string][]string
	// parsed specs cached here.
	parsed map[string]*Subcommand
}

// NewWiscRegistry loads the embedded WISC1 corpus index (nothing is
// decompressed — the index region is stored raw).
func NewWiscRegistry() (*WiscRegistry, error) {
	return NewWiscRegistryFromBytes(wiscCorpus)
}

// NewWiscRegistryFromBytes parses a WISC1 corpus from raw bytes.
func NewWiscRegistryFromBytes(data []byte) (*WiscRegistry, error) {
	if len(data) < len(wiscMagic)+1+8 || string(data[:len(wiscMagic)]) != wiscMagic {
		return nil, fmt.Errorf("not a %s corpus", wiscMagic)
	}
	if data[len(wiscMagic)] != wiscVersion {
		return nil, fmt.Errorf("unsupported corpus version %d", data[len(wiscMagic)])
	}
	indexLen := int(binary.LittleEndian.Uint32(data[len(wiscMagic)+1:]))
	count := binary.LittleEndian.Uint32(data[len(wiscMagic)+5:])
	if len(wiscMagic)+9+indexLen > len(data) {
		return nil, fmt.Errorf("corrupt corpus index")
	}

	r := &WiscRegistry{
		corpus:    data,
		entries:   make(map[string]wiscEntry, count),
		primaryOf: map[string]string{},
		rootNames: map[string][]string{},
		parsed:    map[string]*Subcommand{},
	}

	// First pass: the entries map. KEY (the alias-stomp rule): a nested spec
	// (gcloud/docker) may claim an alias that IS a primary elsewhere
	// ("docker"); letting the alias overwrite the primary silently swaps the
	// spec. Primaries win; among aliases the first stays.
	rest := data[len(wiscMagic)+9 : len(wiscMagic)+9+indexLen]
	for i := uint32(0); i < count; i++ {
		e, n, err := nextWiscEntry(rest)
		if err != nil {
			return nil, err
		}
		rest = rest[n:]
		if existing, ok := r.entries[e.name]; ok {
			if existing.isPrimary || !e.isPrimary {
				continue // primary stays / first alias stays
			}
		}
		r.entries[e.name] = e
		if e.isPrimary {
			r.primaries = append(r.primaries, e.name)
		}
	}
	slices.Sort(r.primaries)

	// Second pass: group all names by blob so RootMeta lists aliases without
	// decoding anything, and alias -> primary resolution is a map hit.
	groups := map[string][]string{} // primary name -> its blob's names
	primaryByBlob := map[string]string{}
	for _, name := range r.primaries {
		key := wiscBlobKey(r.entries[name])
		primaryByBlob[key] = name
		groups[name] = []string{name}
	}
	for _, name := range wiscIndexNames(data) {
		e, ok := r.entries[name]
		if !ok {
			continue // dropped duplicate
		}
		key := wiscBlobKey(e)
		if e.isPrimary {
			continue // group seeded above, index order preserved
		}
		if primary, ok := primaryByBlob[key]; ok {
			groups[primary] = append(groups[primary], name)
			r.primaryOf[name] = primary
		}
	}
	r.rootNames = groups
	return r, nil
}

func wiscBlobKey(e wiscEntry) string {
	var b [8]byte
	binary.LittleEndian.PutUint32(b[0:4], e.blobOff)
	binary.LittleEndian.PutUint32(b[4:8], e.blobLen)
	return string(b[:])
}

// wiscIndexNames re-walks the raw index, returning each entry's name in
// index order (duplicates included; callers dedupe via the entries map).
func wiscIndexNames(data []byte) []string {
	indexLen := int(binary.LittleEndian.Uint32(data[len(wiscMagic)+1:]))
	count := binary.LittleEndian.Uint32(data[len(wiscMagic)+5:])
	rest := data[len(wiscMagic)+9 : len(wiscMagic)+9+indexLen]
	names := make([]string, 0, count)
	for i := uint32(0); i < count && len(rest) > 0; i++ {
		e, n, err := nextWiscEntry(rest)
		if err != nil {
			break
		}
		rest = rest[n:]
		names = append(names, e.name)
	}
	return names
}

// nextWiscEntry reads ONE entry from the front of the index region and
// returns the number of bytes consumed.
func nextWiscEntry(entries []byte) (wiscEntry, int, error) {
	r := &wiscReader{buf: entries}
	nameLen, err := r.u16()
	if err != nil {
		return wiscEntry{}, 0, err
	}
	name, err := r.bytes(int(nameLen))
	if err != nil {
		return wiscEntry{}, 0, err
	}
	flag, err := r.u8()
	if err != nil {
		return wiscEntry{}, 0, err
	}
	off, err := r.u32()
	if err != nil {
		return wiscEntry{}, 0, err
	}
	ln, err := r.u32()
	if err != nil {
		return wiscEntry{}, 0, err
	}
	return wiscEntry{name: string(name), blobOff: off, blobLen: ln, isPrimary: flag == 1}, r.pos, nil
}

// Names returns every primary spec name, sorted.
func (r *WiscRegistry) Names() []string { return r.primaries }

// Has reports whether a spec name (or alias) is registered.
func (r *WiscRegistry) Has(name string) bool {
	_, ok := r.entries[name]
	return ok
}

// RootMeta is the root-level fact first-word completion needs, available
// without decompressing anything.
type RootMeta struct {
	Names    []string
	Icon     *string
	Priority *uint8
}

// RootMeta returns the root facts of a spec, or nil if unknown.
// Corpus v1 carries names only: icon/priority live in the blob and stay nil
// until a format bump moves them into the index.
func (r *WiscRegistry) RootMeta(name string) *RootMeta {
	e, ok := r.entries[name]
	if !ok {
		return nil
	}
	primary := name
	if !e.isPrimary {
		p, ok := r.primaryOf[name]
		if !ok {
			return nil
		}
		primary = p
	}
	names, ok := r.rootNames[primary]
	if !ok {
		return nil
	}
	return &RootMeta{Names: names}
}

// GetSpec returns a parsed spec by name, decompressing exactly one small
// zlib blob on first lookup and caching the result.
func (r *WiscRegistry) GetSpec(name string) *Subcommand {
	r.mu.RLock()
	s, ok := r.parsed[name]
	r.mu.RUnlock()
	if ok {
		return s
	}
	e, ok := r.entries[name]
	if !ok {
		return nil
	}
	if !e.isPrimary {
		p, ok := r.primaryOf[name]
		if !ok {
			return nil
		}
		e = r.entries[p]
	}
	s = r.decodeBlob(e.blobOff, e.blobLen)
	if s == nil {
		return nil
	}
	r.mu.Lock()
	r.parsed[name] = s
	r.mu.Unlock()
	return s
}

// LoadSpecByPath resolves a load_spec: SpecPath reference (e.g. aws/ec2).
func (r *WiscRegistry) LoadSpecByPath(name string) *Subcommand { return r.GetSpec(name) }

// decodeBlob inflates the spec's blob and decodes its record.
func (r *WiscRegistry) decodeBlob(off, ln uint32) *Subcommand {
	start, end := int(off), int(off)+int(ln)
	if start < 0 || end > len(r.corpus) {
		return nil
	}
	zr, err := zlib.NewReader(bytes.NewReader(r.corpus[start:end]))
	if err != nil {
		return nil
	}
	raw, err := io.ReadAll(zr)
	zr.Close()
	if err != nil {
		return nil
	}
	s, err := decodeWiscSpec(raw)
	if err != nil {
		return nil
	}
	return s
}

// SpecSource is the registry surface the suggest engine and CLI consume;
// WiscRegistry is the implementation, the retired bundle registry the
// documentation of the format it replaced.
type SpecSource interface {
	GetSpec(name string) *Subcommand
	Names() []string
	RootMeta(name string) *RootMeta
	Has(name string) bool
	LoadSpecByPath(name string) *Subcommand
}

// ---- record decoding ----

// wiscReader is a bounds-checked cursor over a byte region.
type wiscReader struct {
	buf []byte
	pos int
}

func (r *wiscReader) u8() (uint8, error) {
	if r.pos+1 > len(r.buf) {
		return 0, fmt.Errorf("wisc: short record")
	}
	v := r.buf[r.pos]
	r.pos++
	return v, nil
}

func (r *wiscReader) u16() (uint16, error) {
	if r.pos+2 > len(r.buf) {
		return 0, fmt.Errorf("wisc: short record")
	}
	v := binary.LittleEndian.Uint16(r.buf[r.pos:])
	r.pos += 2
	return v, nil
}

func (r *wiscReader) u32() (uint32, error) {
	if r.pos+4 > len(r.buf) {
		return 0, fmt.Errorf("wisc: short record")
	}
	v := binary.LittleEndian.Uint32(r.buf[r.pos:])
	r.pos += 4
	return v, nil
}

// bytes returns a view into the record; the record's backing array (the
// freshly inflated blob) outlives every decoded string that aliases it.
func (r *wiscReader) bytes(n int) ([]byte, error) {
	if n < 0 || r.pos+n > len(r.buf) {
		return nil, fmt.Errorf("wisc: short record")
	}
	s := r.buf[r.pos : r.pos+n]
	r.pos += n
	return s, nil
}

// str reads a raw length-prefixed string (the encoder's putStr shape).
func (r *wiscReader) str() (string, error) {
	n, err := r.u16()
	if err != nil {
		return "", err
	}
	b, err := r.bytes(int(n))
	if err != nil {
		return "", err
	}
	return string(b), nil
}

// strOpt reads a presence-byte guarded string; nil when the flag is 0.
func (r *wiscReader) strOpt() (*string, error) {
	has, err := r.u8()
	if err != nil {
		return nil, err
	}
	if has == 0 {
		return nil, nil
	}
	s, err := r.str()
	if err != nil {
		return nil, err
	}
	return &s, nil
}

// strFlag reads `flag+str` for optional plain-string fields (the model
// stores FilterStrategy as a plain string; "" means absent).
func (r *wiscReader) strFlag() (string, error) {
	has, err := r.u8()
	if err != nil {
		return "", err
	}
	if has == 0 {
		return "", nil
	}
	return r.str()
}

// strFlagPtr reads `flag+str` for optional pointer-string fields.
func (r *wiscReader) strFlagPtr() (*string, error) {
	has, err := r.u8()
	if err != nil {
		return nil, err
	}
	if has == 0 {
		return nil, nil
	}
	s, err := r.str()
	if err != nil {
		return nil, err
	}
	return &s, nil
}

// flag reads a boolean presence byte.
func (r *wiscReader) flag() (bool, error) {
	v, err := r.u8()
	if err != nil {
		return false, err
	}
	return v != 0, nil
}

// u8Opt reads `flag + u8` for optional numeric fields (priority).
func (r *wiscReader) u8Opt() (*uint8, error) {
	has, err := r.u8()
	if err != nil {
		return nil, err
	}
	if has == 0 {
		return nil, nil
	}
	v, err := r.u8()
	if err != nil {
		return nil, err
	}
	return &v, nil
}

// strList reads a u16 count plus that many raw strings.
func (r *wiscReader) strList() ([]string, error) {
	n, err := r.u16()
	if err != nil {
		return nil, err
	}
	if n == 0 {
		return nil, nil
	}
	out := make([]string, n)
	for i := range out {
		if out[i], err = r.str(); err != nil {
			return nil, err
		}
	}
	return out, nil
}

// decodeWiscSpec decodes one decompressed blob into a Subcommand tree.
// A non-nil error means the blob and the field order disagree — treat the
// spec as missing rather than serve a silently corrupted one.
func decodeWiscSpec(blob []byte) (*Subcommand, error) {
	r := &wiscReader{buf: blob}
	s, err := decodeWiscSub(r)
	if err != nil {
		return nil, err
	}
	if r.pos != len(blob) {
		return nil, fmt.Errorf("wisc: %d trailing bytes after spec record", len(blob)-r.pos)
	}
	return s, nil
}

func decodeWiscSub(r *wiscReader) (*Subcommand, error) {
	s := &Subcommand{}
	var err error
	if s.Names, err = r.strList(); err != nil {
		return nil, err
	}
	if s.DisplayName, err = r.strOpt(); err != nil {
		return nil, err
	}
	if s.Description, err = r.strOpt(); err != nil {
		return nil, err
	}
	if s.RequiresSubcommand, err = r.flag(); err != nil {
		return nil, err
	}
	if fs, err := r.strFlag(); err != nil {
		return nil, err
	} else {
		s.FilterStrategy = FilterStrategy(fs)
	}
	var posix, precede uint8
	if posix, err = r.u8(); err != nil {
		return nil, err
	}
	if precede, err = r.u8(); err != nil {
		return nil, err
	}
	s.ParserDirectives = ParserDirectives{
		FlagsArePosixNoncompliant:   posix != 0,
		OptionsMustPrecedeArguments: precede != 0,
	}
	if s.ParserDirectives.OptionArgSeparators, err = r.strList(); err != nil {
		return nil, err
	}
	if s.Priority, err = r.u8Opt(); err != nil {
		return nil, err
	}
	if s.Hidden, err = r.flag(); err != nil {
		return nil, err
	}
	if s.IsDangerous, err = r.flag(); err != nil {
		return nil, err
	}
	if s.Deprecated, err = r.flag(); err != nil {
		return nil, err
	}
	if s.Icon, err = r.strOpt(); err != nil {
		return nil, err
	}
	if hasLoad, err := r.u8(); err != nil {
		return nil, err
	} else if hasLoad != 0 {
		if s.LoadSpec, err = decodeWiscLoadSpec(r); err != nil {
			return nil, err
		}
	}

	var n uint16
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		s.Subcommands = make([]Subcommand, n)
		for i := range s.Subcommands {
			sub, err := decodeWiscSub(r)
			if err != nil {
				return nil, err
			}
			s.Subcommands[i] = *sub
		}
	}
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		s.Options = make([]Opt, n)
		for i := range s.Options {
			o, err := decodeWiscOpt(r)
			if err != nil {
				return nil, err
			}
			s.Options[i] = *o
		}
	}
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		s.Args = make([]Arg, n)
		for i := range s.Args {
			a, err := decodeWiscArg(r)
			if err != nil {
				return nil, err
			}
			s.Args[i] = *a
		}
	}
	return s, nil
}

func decodeWiscLoadSpec(r *wiscReader) (*LoadSpec, error) {
	l := &LoadSpec{}
	var err error
	if l.Kind, err = r.str(); err != nil {
		return nil, err
	}
	if l.Name, err = r.str(); err != nil {
		return nil, err
	}
	if hasSpec, err := r.u8(); err != nil {
		return nil, err
	} else if hasSpec != 0 {
		// Decode regardless of kind to keep the cursor in sync; only
		// "inline" specs carry the payload in practice.
		if l.Spec, err = decodeWiscSub(r); err != nil {
			return nil, err
		}
	}
	return l, nil
}

func decodeWiscOpt(r *wiscReader) (*Opt, error) {
	o := &Opt{}
	var err error
	if o.Names, err = r.strList(); err != nil {
		return nil, err
	}
	if o.DisplayName, err = r.strOpt(); err != nil {
		return nil, err
	}
	if o.Description, err = r.strOpt(); err != nil {
		return nil, err
	}
	if o.IsPersistent, err = r.flag(); err != nil {
		return nil, err
	}
	if o.IsRequired, err = r.flag(); err != nil {
		return nil, err
	}
	rep, err := r.u8()
	if err != nil {
		return nil, err
	}
	switch rep {
	case 1:
		o.IsRepeatable = Repeatable{Bool: true, Set: true}
	case 2:
		if o.IsRepeatable.N, err = r.u16(); err != nil {
			return nil, err
		}
		o.IsRepeatable.Set = true
	}
	if o.RequiresSeparator, err = r.strFlagPtr(); err != nil {
		return nil, err
	}
	if o.ExclusiveOn, err = r.strList(); err != nil {
		return nil, err
	}
	if o.DependsOn, err = r.strList(); err != nil {
		return nil, err
	}
	if o.Priority, err = r.u8Opt(); err != nil {
		return nil, err
	}
	if o.Hidden, err = r.flag(); err != nil {
		return nil, err
	}
	if o.Deprecated, err = r.flag(); err != nil {
		return nil, err
	}
	if o.Icon, err = r.strOpt(); err != nil {
		return nil, err
	}
	var n uint16
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		o.Args = make([]Arg, n)
		for i := range o.Args {
			a, err := decodeWiscArg(r)
			if err != nil {
				return nil, err
			}
			o.Args[i] = *a
		}
	}
	// KEY: the corpus stores Fig's original spelling (`--opt=PLACEHOLDER`);
	// the bundle path normalized at JSON parse time, so decode does the same.
	normalizeOptNames(o.Names)
	return o, nil
}

func decodeWiscArg(r *wiscReader) (*Arg, error) {
	a := &Arg{}
	var err error
	if a.Name, err = r.strOpt(); err != nil {
		return nil, err
	}
	if a.Description, err = r.strOpt(); err != nil {
		return nil, err
	}
	var n uint16
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		a.Suggestions = make([]Suggestion, n)
		for i := range a.Suggestions {
			if a.Suggestions[i], err = decodeWiscSug(r); err != nil {
				return nil, err
			}
		}
	}
	if n, err = r.u16(); err != nil {
		return nil, err
	}
	if n > 0 {
		a.Generators = make([]Generator, n)
		for i := range a.Generators {
			g, err := decodeWiscGen(r)
			if err != nil {
				return nil, err
			}
			a.Generators[i] = *g
		}
	}
	if tpls, err := r.strList(); err != nil {
		return nil, err
	} else {
		for _, tpl := range tpls {
			a.Templates = append(a.Templates, Template(tpl))
		}
	}
	if a.IsVariadic, err = r.flag(); err != nil {
		return nil, err
	}
	if a.IsOptional, err = r.flag(); err != nil {
		return nil, err
	}
	if a.IsCommand, err = r.flag(); err != nil {
		return nil, err
	}
	if a.IsScript, err = r.flag(); err != nil {
		return nil, err
	}
	if a.Debounce, err = r.flag(); err != nil {
		return nil, err
	}
	if a.OptionsCanBreakVariadicArg, err = r.flag(); err != nil {
		return nil, err
	}
	var fs string
	if fs, err = r.strFlag(); err != nil {
		return nil, err
	}
	a.FilterStrategy = FilterStrategy(fs)
	if a.Default, err = r.strOpt(); err != nil {
		return nil, err
	}
	if hasLoad, err := r.u8(); err != nil {
		return nil, err
	} else if hasLoad != 0 {
		if a.LoadSpec, err = decodeWiscLoadSpec(r); err != nil {
			return nil, err
		}
	}
	return a, nil
}

func decodeWiscSug(r *wiscReader) (Suggestion, error) {
	s := Suggestion{}
	var err error
	if s.Name, err = r.str(); err != nil {
		return s, err
	}
	if s.AllNames, err = r.strList(); err != nil {
		return s, err
	}
	if s.DisplayName, err = r.strOpt(); err != nil {
		return s, err
	}
	if s.InsertValue, err = r.strOpt(); err != nil {
		return s, err
	}
	if s.Description, err = r.strOpt(); err != nil {
		return s, err
	}
	if s.Icon, err = r.strOpt(); err != nil {
		return s, err
	}
	ord, err := r.u8()
	if err != nil {
		return s, err
	}
	s.Type = wiscTypeFromOrdinal(ord)
	if s.Priority, err = r.u8Opt(); err != nil {
		return s, err
	}
	if s.IsDangerous, err = r.flag(); err != nil {
		return s, err
	}
	if s.Hidden, err = r.flag(); err != nil {
		return s, err
	}
	if s.Deprecated, err = r.flag(); err != nil {
		return s, err
	}
	return s, nil
}

// wiscTypeFromOrdinal maps the corpus's u8 type ordinals (0 arg, 1 folder,
// 2 file, 3 subcommand, 4 option, 5 special, 6 mixin, 7 shortcut).
func wiscTypeFromOrdinal(ord uint8) SuggestionType {
	switch ord {
	case 1:
		return TypeFolder
	case 2:
		return TypeFile
	case 3:
		return TypeSubcommand
	case 4:
		return TypeOption
	case 5:
		return TypeSpecial
	case 6:
		return TypeMixin
	case 7:
		return TypeShortcut
	default:
		return TypeArg
	}
}

func decodeWiscGen(r *wiscReader) (*Generator, error) {
	g := &Generator{}
	var err error
	var kind, template, reader, path string
	if kind, err = r.str(); err != nil {
		return nil, err
	}
	g.Kind = GeneratorKind(kind)
	if template, err = r.str(); err != nil {
		return nil, err
	}
	g.Template = Template(template)
	if g.Pattern, err = r.str(); err != nil {
		return nil, err
	}
	if reader, err = r.str(); err != nil {
		return nil, err
	}
	g.ProjectReader = reader
	if g.FnID, err = r.u32(); err != nil {
		return nil, err
	}
	if path, err = r.str(); err != nil {
		return nil, err
	}
	g.Path = path
	if g.ContentContains, err = r.strOpt(); err != nil {
		return nil, err
	}
	if hasSub, err := r.u8(); err != nil {
		return nil, err
	} else if hasSub != 0 {
		if g.Subcommand, err = decodeWiscSub(r); err != nil {
			return nil, err
		}
	}
	if hasScript, err := r.u8(); err != nil {
		return nil, err
	} else if hasScript != 0 {
		if g.Script, err = decodeWiscScript(r); err != nil {
			return nil, err
		}
	}
	return g, nil
}

func decodeWiscScript(r *wiscReader) (*ScriptGen, error) {
	sg := &ScriptGen{}
	var kind, script, template string
	var err error
	if kind, err = r.str(); err != nil {
		return nil, err
	}
	if script, err = r.str(); err != nil {
		return nil, err
	}
	if template, err = r.str(); err != nil {
		return nil, err
	}
	sg.Input = ScriptInput{Kind: kind, Script: script, Template: template}
	if sg.Input.Argv, err = r.strList(); err != nil {
		return nil, err
	}
	if sg.SplitOn, err = r.strOpt(); err != nil {
		return nil, err
	}
	if hasPP, err := r.u8(); err != nil {
		return nil, err
	} else if hasPP != 0 {
		if sg.PostProcess, err = decodeWiscPost(r); err != nil {
			return nil, err
		}
	}
	if sg.TimeoutMs, err = r.u32(); err != nil {
		return nil, err
	}
	if hasCache, err := r.u8(); err != nil {
		return nil, err
	} else if hasCache != 0 {
		var strategy string
		var ttl uint32
		var byDir uint8
		if strategy, err = r.str(); err != nil {
			return nil, err
		}
		if ttl, err = r.u32(); err != nil {
			return nil, err
		}
		if byDir, err = r.u8(); err != nil {
			return nil, err
		}
		sg.Cache = &CacheSpec{Strategy: strategy, TTLSecs: uint64(ttl), ByDir: byDir != 0}
	}
	return sg, nil
}

func decodeWiscPost(r *wiscReader) (PostProcess, error) {
	p := PostProcess{}
	var err error
	var kind, sep, path string
	if kind, err = r.str(); err != nil {
		return p, err
	}
	p.Kind = PostProcessKind(kind)
	if sep, err = r.str(); err != nil {
		return p, err
	}
	p.Sep = sep
	if p.SkipPrefixes, err = r.strList(); err != nil {
		return p, err
	}
	if hasInner, err := r.u8(); err != nil {
		return p, err
	} else if hasInner != 0 {
		if p.Inner, err = decodeWiscPostPtr(r); err != nil {
			return p, err
		}
	}
	if path, err = r.str(); err != nil {
		return p, err
	}
	p.Path = path
	if p.Index, err = r.u8(); err != nil {
		return p, err
	}
	if p.FnID, err = r.u32(); err != nil {
		return p, err
	}
	return p, nil
}

func decodeWiscPostPtr(r *wiscReader) (*PostProcess, error) {
	p, err := decodeWiscPost(r)
	if err != nil {
		return nil, err
	}
	return &p, nil
}

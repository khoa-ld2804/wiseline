package spec

import (
	"embed"
	"encoding/binary"
	"encoding/json"
	"fmt"
	"slices"
	"sync"

	"github.com/klauspost/compress/zstd"
)

//go:embed bundle.bin
var bundleFS embed.FS

// bundleMagic heads the embedded spec bundle: an index plus independent zstd
// frames, so one lookup decompresses only the frame holding its spec.
// KEY: decompressing all ~78 MB of spec JSON at every start would cost
// ~180 ms and ~80 MB resident; the lazy index keeps startup at ~3 ms.
const bundleMagic = "ISHBNDL1"

type frameRef struct {
	off    uint32
	comp   uint32
	rawLen uint32
}

type indexedSpec struct {
	frame    uint32
	offset   uint32
	length   uint32
	names    []string
	icon     *string
	priority *uint8
}

type bundleIndex struct {
	Version uint32                     `json:"version"`
	Frames  [][]uint32                 `json:"frames"`
	Specs   map[string]json.RawMessage `json:"specs"`
}

// Registry is a lazy-loading spec registry: name -> byte range in a bundle
// frame, deserialized on first GetSpec and cached.
type Registry struct {
	mu       sync.RWMutex
	frames   []frameRef
	frameEnd int // byte offset where the frame region starts in the bundle
	indexed  map[string]*indexedSpec
	aliases  map[string]string // root alias -> primary bundle key
	parsed   map[string]*Subcommand
	names    []string // sorted primary names, built once
	bundle   []byte
	zctx     *zstd.Decoder
}

// NewRegistry loads the embedded bundle index (nothing decompressed but the
// index frame itself).
func NewRegistry() (*Registry, error) {
	data, err := bundleFS.ReadFile("bundle.bin")
	if err != nil {
		return nil, err
	}
	return NewRegistryFromBytes(data)
}

// NewRegistryFromBytes parses an ISHBNDL1 bundle from raw bytes.
func NewRegistryFromBytes(data []byte) (*Registry, error) {
	if len(data) < len(bundleMagic)+8 || string(data[:len(bundleMagic)]) != bundleMagic {
		return nil, fmt.Errorf("not an %s bundle", bundleMagic)
	}
	head := data[len(bundleMagic):]
	indexComp := binary.LittleEndian.Uint32(head[0:4])
	indexRaw := binary.LittleEndian.Uint32(head[4:8])
	indexBytes := head[8 : 8+indexComp]

	zctx, err := zstd.NewReader(nil)
	if err != nil {
		return nil, err
	}
	raw, err := zctx.DecodeAll(indexBytes, nil)
	if err != nil || len(raw) != int(indexRaw) {
		return nil, fmt.Errorf("corrupt index frame")
	}
	var idx bundleIndex
	if err := json.Unmarshal(raw, &idx); err != nil {
		return nil, err
	}
	if idx.Version != 1 {
		return nil, fmt.Errorf("unsupported bundle version %d", idx.Version)
	}

	r := &Registry{
		frameEnd: len(bundleMagic) + 8 + int(indexComp),
		indexed:  make(map[string]*indexedSpec, len(idx.Specs)),
		aliases:  map[string]string{},
		parsed:   map[string]*Subcommand{},
		bundle:   data,
		zctx:     zctx,
	}
	for _, f := range idx.Frames {
		if len(f) != 3 {
			return nil, fmt.Errorf("bad frame entry")
		}
		r.frames = append(r.frames, frameRef{f[0], f[1], f[2]})
	}
	for name, rawSpec := range idx.Specs {
		var fields []json.RawMessage
		if err := json.Unmarshal(rawSpec, &fields); err != nil || len(fields) < 4 {
			continue
		}
		is := &indexedSpec{}
		json.Unmarshal(fields[0], &is.frame)
		json.Unmarshal(fields[1], &is.offset)
		json.Unmarshal(fields[2], &is.length)
		json.Unmarshal(fields[3], &is.names)
		if len(fields) > 4 {
			json.Unmarshal(fields[4], &is.icon)
		}
		if len(fields) > 5 {
			json.Unmarshal(fields[5], &is.priority)
		}
		r.indexed[name] = is
		r.names = append(r.names, name)
		for _, alias := range is.names {
			if alias != name {
				r.aliases[alias] = name
			}
		}
	}
	// Sorted once: top-level completion iterates this list per keystroke.
	slices.Sort(r.names)
	return r, nil
}

// Names returns every primary spec name, sorted.
func (r *Registry) Names() []string { return r.names }

// RootMeta is the root-level fact first-word completion needs, available
// without parsing the spec.
type RootMeta struct {
	Names    []string
	Icon     *string
	Priority *uint8
}

// RootMeta returns the root facts of a spec, or nil if unknown.
func (r *Registry) RootMeta(name string) *RootMeta {
	is, ok := r.indexed[name]
	if !ok {
		return nil
	}
	return &RootMeta{Names: is.names, Icon: is.icon, Priority: is.priority}
}

// Has reports whether a spec name (or alias) is registered.
func (r *Registry) Has(name string) bool {
	if _, ok := r.indexed[name]; ok {
		return true
	}
	_, ok := r.aliases[name]
	return ok
}

// GetSpec returns a parsed spec by name, lazily decompressing the frame that
// holds it and caching the result.
func (r *Registry) GetSpec(name string) *Subcommand {
	r.mu.RLock()
	if s, ok := r.parsed[name]; ok {
		r.mu.RUnlock()
		return s
	}
	is, ok := r.indexed[name]
	if !ok {
		if primary, aliased := r.aliases[name]; aliased {
			is, ok = r.indexed[primary]
		}
	}
	r.mu.RUnlock()
	if !ok {
		return nil
	}

	s := r.decode(is)
	if s == nil {
		return nil
	}
	r.mu.Lock()
	r.parsed[name] = s
	r.mu.Unlock()
	return s
}

// decode decompresses the spec's frame and unmarshals the byte range.
func (r *Registry) decode(is *indexedSpec) *Subcommand {
	if int(is.frame) >= len(r.frames) {
		return nil
	}
	f := r.frames[is.frame]
	start := r.frameEnd + int(f.off)
	end := start + int(f.comp)
	if start < 0 || end > len(r.bundle) {
		return nil
	}
	raw, err := r.zctx.DecodeAll(r.bundle[start:end], nil)
	if err != nil {
		return nil
	}
	from := int(is.offset)
	to := from + int(is.length)
	if from < 0 || from > len(raw) || to > len(raw) {
		return nil
	}
	var s Subcommand
	if err := json.Unmarshal(raw[from:to], &s); err != nil {
		return nil
	}
	return &s
}

// LoadSpecByPath resolves a load_spec: SpecPath reference (e.g. aws/ec2).
func (r *Registry) LoadSpecByPath(name string) *Subcommand { return r.GetSpec(name) }

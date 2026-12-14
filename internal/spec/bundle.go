package spec

import "fmt"

// bundle.go — the RETIRED ISHBNDL1 loader.
//
// The runtime no longer reads this format: the zstd-frame bundle forced an
// ~8 MiB frame decompression plus a JSON re-parse to serve a single spec
// (~24 ms and ~24 MB resident), which the WISC1 corpus (wisc.go) replaces
// with one ~50 KB zlib blob and a hand-decoded binary record per lookup.
// See wisc.go and docs/BENCH.md.
//
// The format is kept documented here because the build-time corpus
// compilers and any offline tooling still speak it:
//
//	"ISHBNDL1" magic
//	u32 LE index_comp_len, u32 LE index_raw_len
//	zstd-compressed index frame: {"version":1, "frames":[[off,comp,raw]...],
//	  "specs": {name: [frame, offset, length, names[], icon?, priority?]}}
//	frame region: per-frame zstd streams holding the specs' JSON bytes

// bundleMagic heads the ISHBNDL1 bundle format (see above).
const bundleMagic = "ISHBNDL1"

// NewRegistry no longer loads the bundle: the runtime path moved to the
// WISC1 corpus (NewWiscRegistry). Kept as a loud stub so stale callers fail
// with an explanation instead of silently shipping the slow path.
func NewRegistry() (*Registry, error) {
	return nil, fmt.Errorf("ISHBNDL1 bundle loading retired from the runtime; use NewWiscRegistry (WISC1 corpus)")
}

// NewRegistryFromBytes is the same stub for callers holding bundle bytes.
func NewRegistryFromBytes(data []byte) (*Registry, error) {
	return nil, fmt.Errorf("ISHBNDL1 bundle loading retired from the runtime; use NewWiscRegistryFromBytes (WISC1 corpus)")
}

// Registry is a placeholder for the retired loader type; nothing may be
// constructed from a bundle anymore.
type Registry struct{}

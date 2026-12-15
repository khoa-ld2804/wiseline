# wiseline (Go) — benchmarks

## WISC corpus port (Dec 2026)

The runtime corpus switched from the ISHBNDL1 zstd-frame bundle
(`internal/spec/bundle.go`, now retired to a stub) to the WISC1 compact
corpus (`internal/spec/corpus/wisc.bin`, `internal/spec/wisc.go`): one
~50 KB zlib blob per spec + hand-decoded binary records, embedded into a
`[]byte` so the OS demand-pages only the touched pages. The
`klauspost/compress` dependency is gone; zlib comes from the Go stdlib.

`complete 'git ch' --text` — cold process per run, median of 15
fork+exec runs (`time.perf_counter` around spawn+wait), peak RSS via
`/usr/bin/time -v` (max across runs):

| Design | median | peak RSS |
|---|---|---|
| Go: ISHBNDL1 zstd frames + JSON parse (before) | 23.9 ms | 24.5 MB |
| **Go: WISC — per-spec flate blobs + binary records** | **~7.0 ms** | **~6.3 MB** |
| Zig: WISC, same design, same machine (reference) | 8.7 ms | 3.9 MB |

(Linux/x86_64, i5-12500T, Fedora 45, warm page cache; three 15-run batches
spanned 3.3–11.0 ms on this box — the machine is bimodal between a ~4 ms
and a ~11 ms CPU clock state — the quoted medians are from the same
interleaved batch, so the Go-vs-Zig comparison is apples to apples.)

- Timing: Go WISC at or below Zig WISC on the same hardware; 2–3× faster
  than the old Go bundle path. A stripped release build
  (`go build -ldflags="-s -w"`) measured 5.8 ms.
- Memory: ~6.3 MB peak vs the old design's 24.5 MB. The remaining gap to
  Zig's 3.9 MB is Go runtime baseline (`--version` alone is ~3.8 MB in
  Go vs 2.0 MB in Zig), not corpus work: one lookup inflates exactly one
  ~50 KB blob. Remaining levers: decode strings as zero-copy views over
  the inflated blob (currently copied), and a GC-percent tune for
  short-lived processes.
- Binary: 13.5 MB unstripped / 11.6 MB stripped (corpus embedded once;
  the retired 4.0 MB `bundle.bin` is no longer embedded).

## 200-command differential (2026-12-15)

200 common-command queries across Go, Zig, inshellisense-rs and Microsoft
inshellisense; per-query wall time includes process spawn, 4 concurrent
workers. Full lists / top-1 are agreement of returned suggestion names:

| Engine | median | p95 | mean | full lists = Go | top-1 = Go |
|---|---:|---:|---:|---:|---:|
| **Go** | 3.66 ms | 8.81 ms | 6.08 ms | — | — |
| Zig | **1.74 ms** | **3.84 ms** | **4.01 ms** | **200/200** | **200/200** |
| inshellisense-rs | 20.72 ms | 41.41 ms | 23.22 ms | 142/200 | 160/200 |
| Microsoft Node | 90.39 ms | 795.35 ms | 190.38 ms | 93/200 | 105/200 |

The initial run reported Zig 10.3 ms vs Go 3.6 ms; the differential JSON
probe was using `std.heap.page_allocator` for the registry (one mmap per
tiny entry) instead of an arena like the real binary. Fixing only the
probe allocator brought Zig to ~2.6 ms (real Zig binary ~2.1 ms); the
parity lists were unaffected.

## Build time

- Go: `go build -ldflags "-s -w" -o wis ./cmd/wis` — 3.16 s clean
  (`GOCACHE` fresh), 0.12 s cached on this box.
- Zig reference: `zig build -Drelease=true` — 19.9 s clean local cache
  with warm global cache (83.1 s fresh global cache).

## Method notes

- Embedding matters as much as the format: `embed.FS` + `ReadFile` copies
  the whole corpus onto the heap at startup; `//go:embed` into a `[]byte`
  variable keeps it in the data section (demand-paged). This alone was
  worth ~16 MB of RSS.
- The old zstd bundle was also a latency problem, not just memory: one
  git lookup forced an ~8 MiB frame decompress + JSON re-parse.

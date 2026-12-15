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

## 1000-query differential on Windows 11 (2026-12-15)

1000 queries: `<spec> ` for every spec, then `<spec> <first two letters of
its first suggestion>` up to 1000. Each query is a cold `complete` process
(spawn included), 4 concurrent workers, engines interleaved per query, idle
machine, sandboxed env (empty KUBECONFIG/AWS config, unreachable
DOCKER_HOST, no GitHub token). Memory = median PeakWorkingSetSize.

| Engine | median | p95 | mean | peak memory | full lists = Go | top-1 = Go |
|---|---:|---:|---:|---:|---:|---:|
| **Zig** (ReleaseFast) | **20.8 ms** | **39.7 ms** | **25.8 ms** | **5.7 MB** | **1000/1000** | **1000/1000** |
| Go | 31.5 ms | 66.4 ms | 39.0 ms | 12.7 MB | — | — |
| inshellisense-rs 0.1.0 | 50.5 ms | 79.9 ms | 55.7 ms | 22.1 MB | 921/1000 | 982/1000 |
| Microsoft inshellisense 0.1.2 | 152.8 ms | 302.1 ms | 233.8 ms | 47.0 MB | 810/1000 | 883/1000 |

Windows process creation alone costs ~18–27 ms, so every engine sits well
above its Linux numbers; the ordering is the same.

Where the other engines disagree with Go/Zig (same withfig specs, different
semantics):

| Cause | inshellisense-rs | Microsoft | Example |
|---|---:|---:|---|
| Two-name option shown by its other name | 32 | 28 | awsume `["-cls", "-csl"]`: Go `-cls`, others `-csl` |
| `dependsOn` option hidden until its dependency is typed | 31 | — | autocannon `--body` needs `-H` |
| Extra entries | 12 | 78 | Microsoft adds cwd paths (`..`); rs adds `cargo +` |
| Same names, different order on priority ties | 1 | 37 | `pnpm `, `appwrite ` |
| Empty result | — | 30 | `ampx `, `aws `, `az ` |
| Go/Zig empty, the other has results | 3 | 9 | `bunx ` (npm package list from a script) |

Microsoft printed no output at all for `nx ` and `nx in` (998/1000 valid).

**Pitfall:** Microsoft inshellisense's JS specs (npm, bun, kamal, ni, …)
run loops like `until [[ -f package.json ]] || [[ $PWD = '/' ]]; do cd ..;
done` through bash with the working directory pasted in for `$PWD`, so
outside a project they never end, and the bash keeps a core busy after the
query returns. Two earlier runs were 2–4× slower for every engine because of
these orphans; the run above reaped them every 2 s (11 during the run).
wiseline's corpus has no such scripts.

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

# wiseline (Zig build) — benchmarks

Measured on the NUC (Fedora 45, x86_64), cold process per run,
medians of 15 fork+exec runs (`perf_counter`), peak RSS via
`/usr/bin/time -v`. Millisecond-scale CLIs deserve microsecond clocks.

## The corpus story in one table

`complete 'git ch' --text` — same corpus, same query, same machine,
cold-process medians of 21 interleaved runs, peak RSS via
`/usr/bin/time -v`:

| Design | median | peak RSS | binary |
|---|---|---|---|
| Go: ISHBNDL1 zstd frames + JSON parse | 23.9 ms | 24.5 MB | 7.6 MB |
| Zig: same zstd-frame design (ReleaseFast) | 22.2 ms | 24.3 MB | 8.9 MB |
| **Go: WISC (stdlib zlib, static, stripped)** | 3.4 ms | 6.1 MB | 11.6 MB |
| **Zig: WISC — per-spec flate blobs + binary records** | **1.8 ms** | **2.6 MB** | 14.6 MB |

Startup alone (`--version`): Zig 0.12 ms vs Go 0.86 ms.

Fresh idle-machine batch (2026-12-15, median of 21 interleaved cold
runs, both at their latest releases): the WISC rows above. An earlier
same-day batch under compile load read 5.7 (Go) vs 3.6 ms (Zig) — the
ratio holds, absolute values scale with machine load. Per-spec decode
cost stays identical; what is left is the Go runtime's own baseline
(~0.9 ms startup, ~3.5 MB floor).

Wrapped session (`start --shell bash`, VmRSS of the wrapper via
`/proc/<pid>/status`): Go steady 10.4 MB → 11.7 MB after an `aws`
popup; Zig steady 2.9 MB → 4.2 MB. Time-to-prompt 0.08 s in both
(bash startup dominates); keystroke→ghost ~2 ms (Go) vs ~9 ms (Zig).

## Go vs Zig, decomposed — it was an algorithm, not the language

The first WISC cut showed Go *beating* Zig 3.3 vs 11.0 ms, which
smelled wrong. Decomposition:

- startup only: Zig 0.11 ms, Go 0.85 ms — Zig wins
- tiny spec vs git's 37 KB blob: both grow by the same ~2.4 ms —
  flate + record decode cost is identical
- registry init in isolation: Go 0.55 ms, Zig **7.61 ms**

The gap was one bug in the Zig loader: alias-to-primary grouping
scanned the whole entries map per entry (1470×2206 + 736×2206 hash-map
iterator steps, ~4.8M) — the very O(n²) grouping flagged below.
Replaced with the Go port's single-pass blob-key map: init 0.54 ms,
full query 3.6 ms. **Same task, same algorithm, same cost in both
languages; the 3.3 vs 11.0 "language gap" never existed.**

Lesson worth keeping: when a cross-language benchmark disagrees with
expectations, decompose before concluding anything about the language
— measure startup alone, per-spec work alone, and init alone.

## Why the frame design was 6.4× worse — and it was not the language

The inherited ISHBNDL1 layout packs ~150 specs per ~8 MiB zstd frame.
Serving ONE spec (git = a few hundred KB) forced an 8 MiB decompression
plus a JSON re-parse into fresh allocations. That ~20 MB of
corpus-shaped cost swamped every runtime difference between Go and Zig —
which is why the first bench round showed the two languages neck and
neck and "GC makes Go fat" never materialized.

WISC (wiseline compact corpus) fixes the granularity, not the codec:

- **one spec = one zlib (flate) blob**, ~50 KB, 64 KiB scratch window —
  a lookup decompresses exactly the spec it needs, nothing else
- **binary records, no JSON at runtime**: the corpus-compiler (build
  time) serializes each spec once; the runtime hand-decodes it into the
  model with zero parsing machinery
- **big binary, lazy memory**: the corpus rides in the data section and
  the OS demand-pages it — only the pages a lookup touches reach RAM

The build-time tool (`zig build corpus-compiler`) is the only place the
8 MiB zstd cost is ever paid, and it pays it once for all 1470 specs.

Encoder and decoder live in the same file (`spec/wisc.zig`) with a
round-trip test, so the pair cannot drift silently. (They drifted once —
a presence-byte vs raw-string mismatch, found via differential tests —
which is why they are co-located now.)

Also caught and fixed on the way: alias entries that stomp primaries
(`gcloud/docker` claimed the alias `docker`, which had to lose to the
real docker primary — primaries win, in both the compiler and the
reader).

## 200-command differential (2026-12-15)

200 common-command queries (`git`, `docker`, `kubectl`, `npm`, `cargo`,
`aws`, …) against Go, Zig, inshellisense-rs and Microsoft inshellisense;
per-query wall time includes process spawn, 4 concurrent workers, same box:

| Engine | median | p95 | mean | full lists equal to Go | top-1 equal |
|---|---:|---:|---:|---:|---:|
| Go | 3.66 ms | 8.81 ms | 6.08 ms | — | — |
| **Zig** | **1.74 ms** | **3.84 ms** | **4.01 ms** | **200/200** | **200/200** |
| inshellisense-rs | 20.72 ms | 41.41 ms | 23.22 ms | 142/200 | 160/200 |
| Microsoft Node (inshellisense) | 90.39 ms | 795.35 ms | 190.38 ms | 93/200 | 105/200 |

Single-thread interleaved batch confirms the direction: Zig 2.85 ms vs
Go 4.24 ms median. Node returned invalid JSON on 4/200 queries (196 ok).

**Benchmark pitfall found and fixed:** the first 200-query run reported
Zig 10.3 ms vs Go 3.6 ms. The JSON probe used `std.heap.page_allocator`
for the registry index (thousands of tiny allocations → separate mmap
sites per entry) instead of the arena the real `wis` binary uses.
Switching only the probe's allocator to `ArenaAllocator(c_allocator)`
moved Zig from ~11 ms to ~2.6 ms on the same query (real `wis`: ~2.1 ms).
Trust the arena-backed numbers; the old table was a harness artifact.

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

## Build and test time

Same box (i5-12500T, Fedora 45, warm page cache, 2026-12-15), `/usr/bin/time -f '%e s'`:

| Command | wall time |
|---|---:|
| `zig build -Drelease=true` (clean local cache, warm Zig global cache) | 19.9 s (659 MB max RSS) |
| same with a **fresh** `ZIG_GLOBAL_CACHE_DIR` | 83.1 s (1.01 GB max RSS) |
| `zig build -Drelease=true` again (cached) | 0.02 s |
| `zig build test` (cached) | 0.01 s |
| Go reference: `go build -ldflags "-s -w" -o wis ./cmd/wis` (fresh `GOCACHE`) | 3.16 s (285 MB max RSS) |

How to build: `zig build -Drelease=true` → `zig-out/bin/wis`. Corpus
rebuild: `sh scripts/update-corpus.sh` (shipped `wisc.bin` + crawled
`corpus/native/*.json` → `corpus-compiler` → `internal/spec/corpus/wisc.bin`).

## Remaining levers

- decode directly into the spec's blob pages (zero-copy views) — the
  decoder already allocates from an arena; views would cut the 3.9 MB
  further
- strip the release binary (`-fstrip`) for size
- ~~O(n²) index grouping at startup~~ — fixed (single-pass blob-key
  map, see the decomposition above); init is 0.54 ms for 2206 entries

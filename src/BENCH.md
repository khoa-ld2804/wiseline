# wiseline-zig — benchmarks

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

## Remaining levers

- decode directly into the spec's blob pages (zero-copy views) — the
  decoder already allocates from an arena; views would cut the 3.9 MB
  further
- strip the release binary (`-fstrip`) for size
- ~~O(n²) index grouping at startup~~ — fixed (single-pass blob-key
  map, see the decomposition above); init is 0.54 ms for 2206 entries

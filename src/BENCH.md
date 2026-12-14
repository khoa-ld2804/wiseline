# wiseline-zig — benchmarks

Measured on the NUC (Fedora 45, x86_64), cold process per run,
medians of 15 fork+exec runs (`perf_counter`), peak RSS via
`/usr/bin/time -v`. Millisecond-scale CLIs deserve microsecond clocks.

## The corpus story in one table

`complete 'git ch' --text` — same corpus, same query, three designs:

| Design | median | peak RSS | binary |
|---|---|---|---|
| Go: ISHBNDL1 zstd frames + JSON parse | 23.9 ms | 24.5 MB | 7.6 MB |
| Zig: same zstd-frame design (ReleaseFast) | 22.2 ms | 24.3 MB | 8.9 MB |
| **Zig: WISC — per-spec flate blobs + binary records** | **10.2 ms** | **3.8 MB** | 8.6 MB |

`--version` startup: 2.0 MB (WISC) vs 4.0 MB (Go).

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
  decoder already allocates from an arena; views would cut the 3.8 MB
  further
- strip the release binary (`-fstrip`) for size
- the O(n²) index grouping at startup is fine at n=1470 (~4k iterations)
  but should become a single pass if the corpus grows

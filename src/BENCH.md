# wiseline-zig — benchmarks

Measured on the NUC (Fedora 45, x86_64), cold process per run.
**Method matters:** these numbers are medians of 15 fork+exec runs timed
with a microsecond clock (python `perf_counter` around `subprocess.run`),
peak RSS via `/usr/bin/time -v`. The first version of this file quoted
"20–30 ms" from a 10 ms-grain shell clock — that was not a measurement,
and it inverted the result. Cold-process medians are the only honest way
to compare millisecond-scale CLIs.

## Go (wiseline) vs Zig (wiseline-zig), same corpus, same query

| Metric | Go 1.27.5 | Zig 0.17.1 ReleaseFast | Zig ReleaseSafe |
|---|---|---|---|
| `complete 'git ch'` median | 24.9 ms (min 20.4) | **22.2 ms (min 21.5)** | 25.0 ms |
| `complete 'git ch'` peak RSS | 24.5–24.7 MB | **24.3 MB** | 25.4 MB |
| `--version` startup peak RSS | 4.0 MB | **1.9 MB** | 2.0 MB |
| binary size | 7.6 MB (stripped) | 9.4 MB (unstripped) | 8.9 MB |

ReleaseFast is the default for `-Drelease=true` since both the Go
reference and this binary ship without runtime checks — ReleaseSafe
trades ~1 MB and ~3 ms for bounds checking if you want it.

## What the numbers actually say

Both runtimes are dominated by the same data, not the same language:
decompressing one spec frame needs a buffer >= `window_len +
block_size_max` (8 MiB + 128 KiB with the std default) plus the
decompressed frame. That is ~20 MB of corpus-shaped memory before
either runtime contributes its baseline. At this heap size Go's GC
headroom barely applies — the "GC makes Go fat" narrative does not
materialize, and the fight is decided by the decoder and startup path,
where Zig wins: faster median, half the startup RSS.

## Where more is available

- the zstd window default is the single biggest memory lever — read
  each frame's declared window and size the scratch buffer exactly
  instead of the 8 MiB default (one function in `bundle.zig`)
- strip the release binary (`-fstrip`) for size parity with Go
- std.compress.zstd is young; a tuned decoder closes the remaining
  decompression-time share of the 22 ms

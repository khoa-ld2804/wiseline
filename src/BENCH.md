# wiseline-zig — benchmarks

Measured on the NUC (Fedora 45, x86_64), cold process, ReleaseSafe build
(`zig build -Drelease=true`), 3 runs each, `/usr/bin/time -v` peak RSS.

## Go (wiseline) vs Zig (wiseline-zig), same corpus, same query

| Metric | Go 1.27.5 | Zig 0.17.1 | 
|---|---|---|
| `complete 'git ch'` wall time | 10–20 ms | 20–30 ms |
| `complete 'git ch'` peak RSS | 24.5–24.7 MB | 25.4 MB |
| `--version` startup peak RSS | 4.0 MB | 2.0 MB |
| binary size | 7.6 MB | 8.9 MB |

## Why Zig does NOT beat Go on the query peak — and that is the finding

Both runtimes are dominated by the same data, not the same language:
decompressing one spec frame needs a buffer >= `window_len + block_size_max`
(8 MiB + 128 KiB with the std default), plus the decompressed frame, plus
the JSON parse arena. That is ~20 MB of *corpus-shaped* memory before
either runtime contributes its baseline (Go ~4 MB, Zig ~2 MB).

The "GC headroom makes Go fat" narrative does not materialize at this
heap size: the live set is small and transient, so Go's GOGC multiplier
barely applies, and it lands *under* the Zig arena peak by ~1 MB.

Where Zig does win, it wins structurally:
- startup baseline: 2.0 vs 4.0 MB (no runtime to initialize)
- deterministic allocation: no collector pauses, ever
- future headroom: the zstd window default is the single biggest lever —
  reading each frame's declared window size and sizing the buffer exactly
  (instead of the 8 MiB default) should cut the peak well under 20 MB,
  a change that is one function in `bundle.zig`.

Debug build (not the numbers above): ~100 ms / higher RSS — always bench
ReleaseSafe.

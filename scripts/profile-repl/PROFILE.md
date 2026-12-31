# REPL profile

On 16 logical CPUs, PR1 is faster than PR2 for new scripts and replay, even after PR2 warms its cache. PR2 uses less CPU per new script but more memory. With a warm cache and one pinned CPU, PR2 is faster for new scripts only.

## Run and reproduce

From the PR2 checkout in the default Linux x86-64 Nix shell, use `just interpreter` to build and archive the pinned interpreter, then `BIRDCAGE_REPL=interpreter just webserver` to opt in for new scripts. Run `just test`, `just test-interpreter` (requires Node.js), and `just lint` in that shell. `just test-interpreter path/to/interpreter.wasm` tests a specific artifact. Keep **`.tools/roc-interpreters/` with SQLite backups** and restore it under the server's working directory: saved recipes refer to exact digests, and replay can need a historical `<sha256>.wasm` even when interpreter mode is disabled. A database backup alone cannot recover those artifacts.

The benchmark needs Python 3, the pinned Nix shell, local `.tools/roc`, and the prebuilt interpreter. From the PR2 checkout:

```sh
repo=$PWD
scratch=$(mktemp -d /tmp/birdcage-repl.XXXXXX)
git worktree add --detach "$scratch/baseline" 24e1664
git worktree add --detach "$scratch/direct" fd1a419
run() { nix develop --no-write-lock-file --offline -c python3 scripts/profile-repl/bench.py "$@"; }
run baseline "$scratch/baseline" --roc-tools "$repo/.tools/roc"
run direct "$scratch/direct" --roc-tools "$repo/.tools/roc"
run interpreter "$repo" --wasm "$repo/build/repl/interpreter.wasm"
```

Repeat all three commands with `--cpu 4` (or the same permitted CPU). The printed `/tmp/profile-repl-*` directory contains metadata, samples, summary and PR2 prep timings (ns/KiB). Use `--samples 1 --cold 0 --preps 1 --warmup 0` for a smoke run. Nothing builds in the input checkouts.

## Results

AMD Ryzen AI 7 350; Zig 0.17.1, Wasmtime 50.0.0, Roc nightly `2026-11-04-2622062`. Baseline `24e1664`, PR1 `fd1a419`, PR2 host `71e3f6f`; interpreter SHA-256 `e6a701708e0d8fb95186a0f71f1914395f31a0ec59a6b0f4719da28d8c3fc1da`.

Each variant/affinity ran 40 warm new/replay pairs per fixture after three discarded warmups, with seeded fixture order. Baseline and PR1 also ran 12 fresh-process pairs per fixture. PR2 ran three independent cache misses (one first execution of each fixture). Live RSS was sampled in a separate pair per fixture. `pure` filters paths, `effect` reads a manifest and handles a missing notes file, and `scan` aggregates 320 paths.

Warm wall ms, median/p95 (nearest rank). New includes staging through the validated result; replay starts with the saved program and replies. Baseline and PR1 still JIT-compile Wasm on every call. PR2 cache misses are separate.

| CPUs | Fixture | Baseline new; replay | PR1 new; replay | PR2 new; replay |
| --- | --- | --- | --- | --- |
| 16 | pure | 25.11/27.77; 4.36/4.84 | 20.75/22.97; 4.29/4.84 | 26.14/26.56; 26.05/27.00 |
| 16 | effect | 23.17/24.81; 4.31/4.79 | 18.71/20.40; 4.21/4.85 | 21.88/22.22; 21.75/21.89 |
| 16 | scan | 27.25/29.63; 4.97/6.04 | 22.67/24.20; 4.67/5.95 | 31.51/31.98; 31.40/31.77 |
| 1 | pure | 37.15/37.42; 13.50/13.71 | 33.09/33.48; 13.41/13.48 | 26.04/26.25; 25.99/26.22 |
| 1 | effect | 41.59/42.28; 19.95/20.09 | 37.48/38.21; 19.79/20.07 | 21.76/21.92; 21.70/21.84 |
| 1 | scan | 39.34/39.91; 14.58/14.71 | 35.38/35.90; 14.52/14.62 | 31.45/31.62; 31.38/31.50 |

Warm new-script phases on 16 CPUs (wall median/p95 ms):

| Fixture | Baseline Roc archive build | Baseline Zig `wasm-ld` | PR1 Roc build + internal link | PR1 Wasmtime start | PR2 guest compile + run |
| --- | --- | --- | --- | --- | --- |
| pure | 15.44/17.19 | 4.62/5.37 | 15.75/17.80 | 4.33/5.00 | 25.12/25.52 |
| effect | 13.41/15.21 | 4.63/5.48 | 13.78/15.25 | 4.27/4.79 | 20.86/21.15 |
| scan | 16.74/18.96 | 4.55/5.52 | 17.20/18.35 | 4.73/6.04 | 30.49/30.96 |

On one CPU, Roc phase medians were 16.37–19.54 ms for baseline and 16.52–19.72 ms for PR1; the separate baseline link was 4.12–4.14 ms. PR1 Wasmtime start (JIT plus instantiation) rose to 13.90–20.36 ms. On 16 CPUs the approximate new CPU cost (sum of phase medians, pure/effect/scan) was 46/57/49 CPU-ms for baseline, 41/52/44 for PR1, and 26/22/31 for PR2.

**Startup and RSS.** On 16 CPUs, fresh-process new medians were 31.8–35.9 ms (baseline) and 27.5–30.9 ms (PR1), versus 45.0–49.6 and 41.0–45.9 ms pinned. OS caches were not dropped. PR2's cache miss (`prepare` with trivial source, including read, digest and JIT) took **1.61–1.69 s wall / 20.5–21.3 CPU-s**, with **1,089–1,105 MiB peak RSS** and **858–941 MiB** resident afterwards. Pinned: **9.66–9.67 s wall / 9.63–9.64 CPU-s**, **461 MiB peak / 362 MiB retained**. On 16 CPUs, first PR2 starts took 4.36–4.44 ms versus ~0.11 ms warm; warm recipe preparation was ~0.01 ms. Sampled live RSS was 59–60 MiB for baseline/PR1 and 898–902 MiB for PR2 (pinned: ~30 and 402–406 MiB). Roc build p95 peak RSS was 84–90 MiB and the separate linker was ~44 MiB on 16 CPUs. RSS peaks are process high-water marks, not concurrent process totals. PR2 used 218.75 MiB linear memory; the 256 MiB store cap is not an RSS cap.

| Per fixture (pure/effect/scan) | Baseline | PR1 | PR2 |
| --- | --- | --- | --- |
| Saved program, bytes | 12,324 / 20,652 / 16,230 | 10,888 / 18,564 / 14,889 | 291 / 218 / 457 |
| Fuel, new and replay | 4,681 / 9,842 / 171,108 | 4,681 / 9,842 / 171,108 | 412,708,990 / 361,053,591 / 483,124,469 |

Baseline also creates a temporary 569–573 KiB archive. PR2's shared module is 36.6 MiB. **Pre-fix build estimate only:** at `9a176c4` the pinned source-to-Wasm build in a disposable worktree with cached Roc/Zig downloads took 259 s wall / 402 CPU-s and 5.46 GiB peak RSS. That built the older interpreter; the current artifact was not rebuilt for this refresh.

**Crossover.** None on 16 CPUs. On CPU 4, dividing the ~9.67 s cache miss by PR2's warm new-script savings gives roughly **1,370 pure / 615 effect / 2,460 scan** new invocations per process. Replay can raise or erase that crossover: PR2 compiles source again, while PR1 JITs the saved Wasm.

The harness compiles each checkout's runtime and uses production `InterpreterCache.prepare`/`start` and the 2B fuel limit. It validates exact tool requests and outputs and dispatches no replay stubs. This measures serial workers, not a loaded server, archived-interpreter fallback, SQLite durability, real tools, or a recommended fuel budget. The PR2 guest phase includes both Roc compilation and interpretation.

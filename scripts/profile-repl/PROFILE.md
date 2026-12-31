# REPL profile

On this 16-logical-CPU host, PR1 has lower end-to-end latency than PR2 for all three workloads, including after PR2 has cached its interpreter. PR2 uses less CPU per new script, but uses more resident memory and reprocesses source during replay. On one pinned CPU, the new-script latency ranking reverses.

## Reproduce

Linux x86-64, Python 3, the pinned Nix shell, local `.tools/roc`, and a built `interpreter.wasm` are required. From the PR2 checkout:

```sh
repo=$PWD
scratch=$(mktemp -d /tmp/birdcage-repl.XXXXXX)
git worktree add --detach "$scratch/baseline" 24e1664
git worktree add --detach "$scratch/direct" 01607a2
run() { nix develop --no-write-lock-file --offline -c python3 scripts/profile-repl/bench.py "$@"; }
run baseline "$scratch/baseline" --roc-tools "$repo/.tools/roc"
run direct "$scratch/direct" --roc-tools "$repo/.tools/roc"
run interpreter "$repo" --wasm "$repo/build/repl/interpreter.wasm"
```

Repeat every command with `--cpu 4` (or another permitted CPU) for a matched pinned comparison. Output goes to a printed `/tmp/profile-repl-*` directory: `meta.json`, raw `samples.jsonl`, `summary.json`, and interpreter `prep.json` (time in ns, process RSS in KiB). Nothing builds in the input checkouts. Use `--samples 1 --cold 0 --preps 1 --warmup 0` for a smoke run.

The harness compiles the checkout's unchanged `wasm_runtime.zig`. Baseline uses the real Roc archive/Zig link path; PR1 uses Roc's direct compile/link. PR2 calls `InterpreterCache.get`, creates a production recipe for new requests, starts a fresh store at the production 2B-fuel limit, and reads remaining fuel from the invocation. Replay reads the saved Wasm or recipe and any saved replies, with no stub dispatch. Every run validates exact tool requests and output. The fixture journal is made of local files, not SQLite or a durability test. No real tools or WASI run.

## Measurements

AMD Ryzen AI 7 350, Zig 0.17.1, Wasmtime 50.0.0, Roc nightly `2026-11-04-2622062`. Runtime revisions: baseline `24e1664`, direct `01607a2`, interpreter host `9a176c4`; Wasm SHA-256 `e4bf7ec9ee324971a84c9024709600c5d9b986e1b94096ee34e92334630b3d1d`.

Per variant and affinity: 40 warm new/replay pairs per fixture after 3 discarded warmups, in seeded fixture order. Native variants also ran 12 new/replay pairs per fixture in fresh processes. PR2 ran three independent cache misses, one first invocation of each fixture, then the warm cohort in the last process. The RSS probe was a separate pair per fixture. `pure` selects paths; `effect` reads a manifest and handles a missing notes file; `scan` walks 320 paths and aggregates counts/bytes.

Warm latency in ms, median/p95 (nearest rank). New includes staging through the validated result; replay starts with the persisted inputs. The runner stays alive; baseline and PR1 still compile a new Wasmtime module on every call. Both columns exclude PR2's interpreter cache miss.

| CPUs | Fixture | Baseline new; replay | PR1 new; replay | PR2 new; replay |
| --- | --- | --- | --- | --- |
| 16 | pure | 24.69/27.41; 4.28/4.69 | 20.53/22.34; 4.27/5.01 | 26.81/27.06; 26.22/26.78 |
| 16 | effect | 23.27/25.66; 4.24/4.89 | 18.79/20.80; 4.37/4.89 | 22.53/22.84; 21.95/22.52 |
| 16 | scan | 26.82/28.34; 4.75/6.04 | 22.38/24.18; 4.81/6.11 | 32.09/32.39; 31.48/31.86 |
| 1 | pure | 37.04/37.45; 13.53/13.68 | 33.09/33.54; 13.39/13.48 | 26.40/26.51; 26.34/26.43 |
| 1 | effect | 41.38/42.04; 20.02/20.19 | 37.50/38.01; 19.77/19.96 | 22.17/22.25; 22.07/22.24 |
| 1 | scan | 39.30/40.01; 14.63/14.94 | 35.21/35.76; 14.45/14.54 | 31.72/31.83; 31.67/31.82 |

On 16 CPUs, native fresh-process new medians were 32.7–36.8 ms (baseline) and 27.2–30.9 ms (PR1), versus 44.8–49.3 and 40.9–45.3 ms pinned. These include runner startup/shutdown, not cold OS caches. PR2's first instance after preparation took 4.2–4.8 ms to start, versus ~0.11 ms warm. The cold cache miss (read, Wasmtime compilation and digest) took **1.60–1.75 s wall / 19.9–21.3 CPU seconds**, with **1,059–1,130 MiB process peak RSS** and **883–980 MiB** resident afterwards. Pinned cache misses took **9.62–9.64 s wall / 9.59–9.61 CPU seconds**, peaking at 472 MiB and retaining 374 MiB. Multicore PR1 start (4.2–4.9 ms warm median) was much faster than pinned (13.9–20.3 ms), at the cost of more CPU time.

On 16 CPUs, approximate total new CPU ms (sum of phase medians) were 45/57/49 baseline, 41/52/44 PR1, and 26/22/32 PR2 (pure/effect/scan). Sampled live RSS was 58–59 MiB native versus 971–975 MiB PR2 (pinned: 30 MiB versus 414–418 MiB). Native Wasm used 0.25 MiB linear memory, PR2 218.75 MiB; the 256 MiB store cap is not an RSS cap. Warm process HWM includes prior activity, not just that script. Roc build p95 peak RSS was 84–90 MiB and baseline's separate Zig link was 44 MiB on 16 CPUs (`wait4`: peak process RSS, not aggregate concurrent memory).

| Per fixture (pure/effect/scan) | Baseline | PR1 | PR2 |
| --- | --- | --- | --- |
| Saved program, bytes | 12,324 / 20,652 / 16,230 | 10,888 / 18,564 / 14,889 | 291 / 218 / 457 |
| Fuel, fresh and replay | 4,681 / 9,842 / 171,108 | 4,681 / 9,842 / 171,108 | 412,709,001 / 361,053,602 / 483,124,480 |

Baseline also creates a temporary ~569–573 KiB archive. PR2's shared module is 36.6 MiB. All three write 53 bytes of stub reply data/status on the effect fixture in this harness, none on the other fixtures.

To time the source-to-Wasm build separately, use a disposable detached PR2 worktree and the pinned `scripts/build-interpreter.sh`. Set `ROC_SOURCE_ARCHIVE` to the cached `build/repl/roc-2622062/source.tar.gz` (the script checks its SHA-256). Copy the cached Zig package tarballs from `~/.cache/zig/p/` to `p/` under a fresh `ZIG_GLOBAL_CACHE_DIR`; don't copy built objects. Run `nix develop --no-write-lock-file --offline -c bash scripts/build-interpreter.sh` there. To force the nested Nix invocation offline, also put a `nix` wrapper on `PATH` that adds `--offline`. One such build on 16 CPUs took **259 s wall / 402 CPU seconds**, peaked at **5.46 GiB RSS** (`wait4`), and produced a byte-identical 38,339,926-byte module. This excludes entering the already-cached outer Nix shell and copying the package tarballs.

There is **no latency crossover on 16 CPUs** with these warm medians: every PR2 new run and replay is slower than PR1. On CPU 4, dividing the ~9.64 s cache miss by PR2's median new-script savings over PR1 gives roughly **1,440 pure / 630 effect / 2,760 scan** new invocations per process to break even. Replays raise or eliminate that crossover because PR2 compiles source again; PR1 only recompiles the existing Wasm in Wasmtime. This is a sequential latency estimate, not a throughput or concurrency model. The native start phase groups Wasmtime compilation and instantiation; PR2 guest time groups Roc compilation and execution. The three small worker snippets do not size a production fuel limit or model HTTP, SQLite, real tool delays, concurrent stores or a loaded server.

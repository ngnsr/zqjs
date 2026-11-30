# ZQJS Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-11-30T08:55:35Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'Battery Power' | lowpowermode         0
- **Zig:** `0.17.1` (`-Doptimize=ReleaseFast`, `smp_allocator`)
- **QuickJS CLI:** `/opt/homebrew/bin/qjs` — `QuickJS version 2026-06-04` (SHA-256: `2b189d0001afc5447329693dbaa8d23c790ab3f44d3f65fe6476ccf2b9559847`)
- **Protocol:** 2 warm-up + 11 alternating measured runs per CLI benchmark; 30x3,600 runs for C frame loop

## 1. Normalized Correctness Parity
| Benchmark | Rule | ZQJS | QuickJS | Node (ref) |
|---|---|---|---|---|
| `arrays.js` | `exact_int` | `49999800` | `49999800` | `49999800` |
| `branch_dense.js` | `exact_int` | `776280958` | `776280958` | `776280958` |
| `call_chain.js` | `exact_int` | `74998997` | `74998997` | `74998997` |
| `closures.js` | `exact_int` | `51500000` | `51500000` | `51500000` |
| `fib.js` | `exact_int` | `514229` | `514229` | `514229` |
| `float_math.js` | `float_finite_exact` | `379494.96686201746` | `379494.96686201746` | `379494.96686201746` |
| `global_reads.js` | `exact_int` | `19999991` | `19999991` | `19999991` |
| `int_loop.js` | `exact_int` | `993972011` | `993972011` | `993972011` |
| `objects.js` | `exact_int` | `6100000` | `6100000` | `6100000` |
| `scopes.js` | `exact_int` | `38999982` | `38999982` | `38999982` |
| `strings.js` | `exact_int` | `1278890` | `1278890` | `1278890` |

## 2. CLI-to-CLI End-to-End Comparison (Startup + Parse + Compile + Run)
| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) |
|---|---:|---|---:|---|---:|---:|---:|
| `arrays.js` | 134.14 | [133.61, 134.86] | 165.47 | [162.84, 166.42] | **0.81x** | 3856 | 1808 |
| `branch_dense.js` | 57.75 | [56.85, 58.39] | 104.79 | [103.60, 107.21] | **0.55x** | 2896 | 1776 |
| `call_chain.js` | 50.73 | [49.45, 59.10] | 51.03 | [48.95, 51.83] | **0.99x** | 3120 | 1792 |
| `closures.js` | 45.21 | [43.93, 46.00] | 120.67 | [118.91, 121.84] | **0.37x** | 3424 | 1808 |
| `fib.js` | 24.31 | [22.60, 25.17] | 32.84 | [32.37, 33.96] | **0.74x** | 3120 | 1776 |
| `float_math.js` | 93.04 | [91.92, 101.95] | 134.01 | [131.48, 135.37] | **0.69x** | 2800 | 1776 |
| `global_reads.js` | 22.84 | [22.70, 26.29] | 24.20 | [23.53, 24.37] | **0.94x** | 2880 | 1776 |
| `int_loop.js` | 42.09 | [40.97, 45.16] | 67.98 | [63.19, 70.73] | **0.62x** | 2912 | 1776 |
| `objects.js` | 26.31 | [26.02, 26.79] | 31.86 | [31.52, 32.42] | **0.83x** | 3856 | 1792 |
| `scopes.js` | 26.64 | [26.36, 27.19] | 34.83 | [34.36, 35.88] | **0.76x** | 2880 | 1792 |
| `strings.js` | 8.30 | [8.10, 8.61] | 11.36 | [11.04, 11.88] | **0.73x** | 3056 | 1776 |

## 3. ZQJS Split-Phase & GC Benchmarks (`zig build bench-js -- --gc`)
```text
# bench-js: zig 0.17.1, aarch64-macos (apple_m4), fast, warmups=2, measured=11, smp_allocator
program	steps	allocated	peak	end	gc(m/M)	compile_med_ms	compile_min_ms	compile_max_ms	exec_med_ms	exec_min_ms	exec_max_ms	total_med_ms	total_min_ms	total_max_ms
bench/suite/js/arrays.js	55800013	92097362	469334	209902	214/0	0.015	0.012	0.032	132.047	131.618	132.917	132.067	131.646	132.939
bench/suite/js/branch_dense.js	23801249	862	862	862	0/0	0.013	0.013	0.015	55.787	54.510	55.897	55.805	54.526	55.913
bench/suite/js/call_chain.js	21000018	1736	1624	1624	0/0	0.009	0.009	0.013	42.127	41.420	42.490	42.144	41.433	42.506
bench/suite/js/closures.js	18000015	92001568	327872	297328	350/0	0.009	0.009	0.034	42.329	41.421	43.178	42.380	41.445	43.225
bench/suite/js/fib.js	9984482	806	806	806	0/0	0.006	0.004	0.012	19.970	19.908	20.209	19.981	19.918	20.220
bench/suite/js/float_math.js	46000020	1298	1186	1186	0/0	0.012	0.010	0.029	95.304	91.632	98.027	95.318	91.646	98.061
bench/suite/js/global_reads.js	11000022	874	874	874	0/0	0.006	0.006	0.008	24.219	24.141	24.279	24.228	24.152	24.290
bench/suite/js/int_loop.js	22000011	618	618	618	0/0	0.006	0.006	0.017	41.121	40.185	42.410	41.132	40.194	42.424
bench/suite/js/objects.js	7600020	40098758	381618	354418	152/0	0.012	0.012	0.013	23.683	23.533	23.807	23.708	23.557	23.832
bench/suite/js/scopes.js	12000013	622	622	622	0/0	0.006	0.006	0.014	24.432	24.333	26.662	24.441	24.342	26.680
bench/suite/js/strings.js	1400013	42714350	286696	253906	162/0	0.006	0.006	0.006	6.359	6.157	6.526	6.373	6.170	6.539
bench/gc/game_100k.js	26402127	394256884	34906918	34829518	1488/3	0.031	0.028	0.040	98.015	97.295	98.995	99.213	98.533	100.149
bench/gc/game_1m.js	26200727	494039152	344716146	344638672	1726/5	0.038	0.031	0.046	153.435	149.712	156.449	165.045	160.956	168.860
bench/gc/game_big_container.js	23202127	360281378	210958710	210720856	1217/4	0.036	0.033	0.054	100.064	98.978	102.367	107.683	106.648	110.395
bench/gc/game_big_dictionary.js	28006327	570895516	82931410	82823120	2030/4	0.046	0.038	0.054	188.745	181.673	243.597	193.180	186.197	248.848
bench/gc/game_growing.js	30603324	470641136	103782930	103717272	1745/5	0.039	0.032	0.052	121.915	121.053	123.116	125.780	124.916	127.089
```

## 4. ZQJS C-ABI Embedding Benchmarks (`zig build bench-c`, separate from QuickJS)
```text
js_to_c_native	runs=11	calls=1000000	med_ms=142.233	min_ms=137.078	max_ms=146.515	ns_per_call=142.2	calls_per_sec=7030717
host_js_c_js_roundtrip	runs=11	trips=100000	med_ms=30.778	min_ms=30.329	max_ms=32.533	ns_per_call=307.8	calls_per_sec=3249074
frame_loop_3600	runs=30	frames_per_run=3600	run_med_ms=61.272	run_p95_ms=62.190	run_min_ms=60.825	run_max_ms=62.900	frame_p50_us=17.00	frame_p95_us=18.00	frame_max_us=60.00	outlier_run=20	outlier_frame=2342	outlier_cpu_us=59.67	heap_bytes=280830	handle_bytes=384	gc_minor=21	gc_major=1	max_gc_pause_us=23.00
```

## 5. Individual CLI Sample Timings (ms, alternating order)
- **`arrays.js`** (`zqjs->qjs`, alternating): zqjs=[133.76, 134.30, 134.09, 134.05, 133.74, 134.38, 134.14, 134.38, 133.61, 134.86, 134.45] | qjs=[164.45, 165.08, 166.42, 165.67, 162.84, 166.22, 165.47, 165.98, 165.47, 164.55, 164.50]
- **`branch_dense.js`** (`zqjs->qjs`, alternating): zqjs=[57.48, 57.75, 57.94, 57.02, 57.70, 57.93, 56.85, 58.39, 57.61, 58.07, 57.81] | qjs=[103.74, 104.60, 104.67, 103.60, 104.79, 105.30, 103.96, 107.21, 105.08, 106.66, 104.91]
- **`call_chain.js`** (`zqjs->qjs`, alternating): zqjs=[49.45, 53.16, 59.10, 50.73, 50.30, 51.04, 50.24, 49.59, 51.02, 53.71, 50.54] | qjs=[48.95, 51.83, 51.58, 51.43, 51.18, 51.03, 50.57, 50.99, 50.83, 51.71, 50.88]
- **`closures.js`** (`zqjs->qjs`, alternating): zqjs=[45.86, 46.00, 44.92, 45.27, 43.93, 45.56, 45.09, 45.44, 44.32, 44.12, 45.21] | qjs=[118.91, 119.83, 120.12, 120.14, 120.96, 120.67, 120.87, 121.84, 121.31, 121.37, 119.40]
- **`fib.js`** (`zqjs->qjs`, alternating): zqjs=[25.17, 22.60, 24.98, 23.89, 23.52, 24.74, 24.31, 24.37, 23.63, 25.02, 22.70] | qjs=[32.89, 32.86, 32.73, 32.76, 33.38, 32.78, 32.75, 32.93, 32.37, 32.84, 33.96]
- **`float_math.js`** (`zqjs->qjs`, alternating): zqjs=[92.33, 93.04, 91.98, 91.92, 94.08, 94.38, 92.65, 101.95, 100.84, 94.75, 93.03] | qjs=[134.21, 135.32, 133.58, 133.76, 133.21, 133.27, 135.37, 135.24, 131.48, 134.26, 134.01]
- **`global_reads.js`** (`zqjs->qjs`, alternating): zqjs=[22.70, 22.71, 22.76, 22.89, 22.78, 22.86, 22.84, 22.79, 26.26, 26.29, 22.89] | qjs=[24.22, 24.19, 24.19, 24.30, 24.23, 24.37, 24.20, 24.22, 24.18, 24.18, 23.53]
- **`int_loop.js`** (`zqjs->qjs`, alternating): zqjs=[41.58, 42.09, 44.44, 42.00, 42.02, 42.35, 40.97, 45.16, 43.69, 43.18, 41.07] | qjs=[69.06, 67.98, 67.13, 66.96, 68.89, 67.11, 68.53, 70.73, 69.13, 66.96, 63.19]
- **`objects.js`** (`zqjs->qjs`, alternating): zqjs=[26.53, 26.24, 26.21, 26.28, 26.22, 26.41, 26.02, 26.53, 26.31, 26.38, 26.79] | qjs=[32.16, 31.78, 32.42, 31.72, 31.52, 31.80, 31.56, 31.94, 31.97, 32.16, 31.86]
- **`scopes.js`** (`zqjs->qjs`, alternating): zqjs=[26.36, 27.00, 26.95, 27.19, 26.97, 26.51, 26.39, 27.17, 26.63, 26.64, 26.41] | qjs=[34.44, 34.59, 34.36, 34.83, 35.23, 34.44, 35.58, 35.88, 35.14, 35.13, 34.39]
- **`strings.js`** (`zqjs->qjs`, alternating): zqjs=[8.30, 8.27, 8.18, 8.32, 8.18, 8.33, 8.23, 8.34, 8.61, 8.45, 8.10] | qjs=[11.04, 11.88, 11.33, 11.87, 11.37, 11.43, 11.48, 11.36, 11.27, 11.22, 11.31]

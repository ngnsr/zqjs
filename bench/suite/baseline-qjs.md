# ZQJS Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-12-01T23:42:37Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'AC Power' | lowpowermode         0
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
| `arrays.js` | 138.61 | [137.85, 167.78] | 166.02 | [164.48, 189.10] | **0.83x** | 4048 | 1936 |
| `branch_dense.js` | 56.90 | [56.03, 57.34] | 105.05 | [103.46, 105.75] | **0.54x** | 3088 | 1904 |
| `call_chain.js` | 53.04 | [51.41, 57.14] | 51.32 | [50.64, 52.15] | **1.03x** | 3232 | 1920 |
| `closures.js` | 44.20 | [43.88, 54.37] | 124.36 | [122.66, 131.00] | **0.36x** | 3552 | 1968 |
| `fib.js` | 25.18 | [24.25, 26.56] | 33.82 | [33.37, 61.59] | **0.74x** | 3232 | 1904 |
| `float_math.js` | 94.98 | [91.90, 96.16] | 135.36 | [133.31, 137.44] | **0.70x** | 3088 | 1904 |
| `global_reads.js` | 21.76 | [21.50, 21.90] | 25.37 | [24.82, 26.75] | **0.86x** | 2992 | 1904 |
| `int_loop.js` | 39.74 | [39.51, 39.97] | 67.97 | [67.13, 71.65] | **0.58x** | 3024 | 1904 |
| `objects.js` | 28.63 | [28.19, 29.39] | 32.67 | [31.92, 33.00] | **0.88x** | 3920 | 1920 |
| `scopes.js` | 23.92 | [23.71, 24.03] | 35.88 | [33.94, 36.14] | **0.67x** | 2992 | 1920 |
| `strings.js` | 9.33 | [9.21, 9.60] | 11.98 | [11.74, 12.54] | **0.78x** | 3184 | 1904 |

## 3. ZQJS Split-Phase & GC Benchmarks (`zig build bench-js -- --gc`)
```text
# bench-js: zig 0.17.1, aarch64-macos (apple_m4), fast, warmups=2, measured=11, smp_allocator
program	steps	allocated	peak	end	gc(m/M)	compile_med_ms	compile_min_ms	compile_max_ms	exec_med_ms	exec_min_ms	exec_max_ms	total_med_ms	total_min_ms	total_max_ms
bench/suite/js/arrays.js	55800013	74495378	405542	354422	149/0	0.033	0.027	0.038	135.451	134.543	155.453	135.510	134.600	155.505
bench/suite/js/branch_dense.js	23600022	862	862	862	0/0	0.028	0.026	0.034	54.010	53.783	54.985	54.051	53.826	55.020
bench/suite/js/call_chain.js	21000018	1736	1624	1624	0/0	0.027	0.021	0.033	44.096	42.980	50.698	44.130	43.016	50.737
bench/suite/js/closures.js	18000015	92001568	327872	297328	350/0	0.027	0.021	0.036	40.565	40.099	41.601	40.615	40.152	41.656
bench/suite/js/fib.js	9984482	806	806	806	0/0	0.017	0.012	0.025	22.775	21.483	24.174	22.800	21.517	24.190
bench/suite/js/float_math.js	46000020	1298	1186	1186	0/0	0.028	0.022	0.032	91.822	91.499	92.488	91.856	91.536	92.524
bench/suite/js/global_reads.js	11000022	874	874	874	0/0	0.016	0.013	0.021	18.897	18.615	19.189	18.918	18.641	19.209
bench/suite/js/int_loop.js	22000011	618	618	618	0/0	0.018	0.016	0.026	37.121	37.068	37.241	37.151	37.095	37.267
bench/suite/js/objects.js	7600020	32096734	368466	199986	122/0	0.027	0.023	0.035	23.787	23.593	23.981	23.834	23.638	24.036
bench/suite/js/scopes.js	12000013	622	622	622	0/0	0.021	0.013	0.093	21.107	20.971	55.929	21.132	20.993	55.960
bench/suite/js/strings.js	1400013	42714350	286696	253906	162/0	0.016	0.007	0.021	6.655	6.409	6.928	6.687	6.427	6.967
bench/gc/game_100k.js	26402127	366816500	30966042	30734214	1382/3	0.048	0.046	0.050	100.626	99.261	106.874	101.784	100.414	108.065
bench/gc/game_1m.js	26200727	436461984	302295614	302201180	1541/5	0.047	0.042	0.049	146.759	144.206	155.641	157.458	154.962	167.703
bench/gc/game_big_container.js	23202127	302700210	168533844	168336366	1031/4	0.049	0.044	0.054	99.028	97.362	100.518	106.428	104.855	107.949
bench/gc/game_big_dictionary.js	28006327	538881532	75035736	74836860	1906/4	0.052	0.046	0.054	218.829	215.875	234.875	223.531	220.325	239.739
bench/gc/game_growing.js	30603324	436560888	93693912	91988992	1608/5	0.048	0.042	0.053	122.729	121.719	123.321	126.553	125.344	126.947
```

## 4. ZQJS C-ABI Embedding Benchmarks (`zig build bench-c`, separate from QuickJS)
```text
js_to_c_native	runs=11	calls=1000000	med_ms=143.876	min_ms=141.658	max_ms=146.368	ns_per_call=143.9	calls_per_sec=6950430
host_js_c_js_roundtrip	runs=11	trips=100000	med_ms=29.468	min_ms=28.561	max_ms=30.758	ns_per_call=294.7	calls_per_sec=3393512
frame_loop_3600	runs=30	frames_per_run=3600	run_med_ms=62.217	run_p95_ms=63.380	run_min_ms=61.173	run_max_ms=77.205	frame_p50_us=17.00	frame_p95_us=18.00	frame_max_us=880.00	outlier_run=10	outlier_frame=1771	outlier_cpu_us=28.96	heap_bytes=134590	handle_bytes=384	gc_minor=17	gc_major=1	max_gc_pause_us=42.00
```

## 5. Individual CLI Sample Timings (ms, alternating order)
- **`arrays.js`** (`zqjs->qjs`, alternating): zqjs=[138.54, 138.89, 138.00, 167.78, 138.86, 147.92, 139.12, 138.61, 137.85, 138.52, 138.22] | qjs=[165.70, 165.35, 165.94, 164.48, 165.28, 166.14, 189.10, 167.05, 166.02, 167.12, 166.61]
- **`branch_dense.js`** (`zqjs->qjs`, alternating): zqjs=[56.03, 56.90, 57.32, 57.27, 56.91, 56.67, 56.90, 56.52, 56.83, 57.34, 56.36] | qjs=[105.05, 105.75, 103.68, 105.63, 105.21, 104.59, 104.76, 103.46, 103.84, 105.20, 105.23]
- **`call_chain.js`** (`zqjs->qjs`, alternating): zqjs=[52.86, 51.56, 56.36, 57.14, 51.41, 53.96, 51.74, 53.82, 53.04, 53.28, 51.89] | qjs=[51.32, 51.78, 50.64, 50.77, 52.15, 51.83, 50.88, 51.31, 50.85, 51.47, 51.52]
- **`closures.js`** (`zqjs->qjs`, alternating): zqjs=[44.13, 44.20, 44.22, 44.28, 43.92, 43.88, 44.30, 44.11, 44.02, 44.36, 54.37] | qjs=[122.89, 124.07, 126.29, 124.47, 122.92, 122.66, 124.00, 125.07, 131.00, 124.36, 125.14]
- **`fib.js`** (`zqjs->qjs`, alternating): zqjs=[25.96, 24.56, 26.02, 25.01, 25.06, 25.43, 26.56, 25.07, 25.18, 24.25, 25.19] | qjs=[61.59, 34.15, 33.72, 33.72, 33.70, 33.82, 34.12, 33.94, 33.37, 33.82, 33.99]
- **`float_math.js`** (`zqjs->qjs`, alternating): zqjs=[95.23, 95.46, 94.50, 96.16, 91.90, 94.98, 95.40, 95.28, 94.92, 91.92, 94.74] | qjs=[134.77, 135.36, 133.46, 135.65, 135.32, 135.54, 137.24, 135.55, 133.49, 137.44, 133.31]
- **`global_reads.js`** (`zqjs->qjs`, alternating): zqjs=[21.76, 21.84, 21.86, 21.59, 21.61, 21.90, 21.50, 21.68, 21.88, 21.61, 21.87] | qjs=[25.09, 25.39, 25.60, 25.37, 25.46, 24.82, 25.22, 25.56, 25.01, 25.10, 26.75]
- **`int_loop.js`** (`zqjs->qjs`, alternating): zqjs=[39.51, 39.69, 39.94, 39.97, 39.75, 39.70, 39.56, 39.74, 39.69, 39.77, 39.81] | qjs=[67.59, 67.13, 67.25, 67.20, 71.31, 67.56, 71.65, 70.19, 67.97, 68.81, 68.14]
- **`objects.js`** (`zqjs->qjs`, alternating): zqjs=[28.50, 28.19, 28.44, 28.94, 28.34, 29.39, 28.45, 28.63, 28.65, 29.03, 28.67] | qjs=[32.70, 32.59, 31.92, 32.72, 32.66, 33.00, 32.67, 32.35, 32.76, 32.94, 32.43]
- **`scopes.js`** (`zqjs->qjs`, alternating): zqjs=[23.92, 23.74, 23.91, 23.97, 24.03, 23.71, 23.91, 24.00, 24.02, 23.96, 23.71] | qjs=[33.94, 36.03, 35.88, 36.02, 35.28, 35.54, 36.14, 36.09, 35.59, 35.75, 35.95]
- **`strings.js`** (`zqjs->qjs`, alternating): zqjs=[9.38, 9.30, 9.23, 9.60, 9.39, 9.42, 9.32, 9.21, 9.33, 9.37, 9.31] | qjs=[11.80, 12.36, 12.41, 11.97, 11.80, 12.21, 11.97, 12.05, 11.74, 11.98, 12.54]

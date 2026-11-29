# ZQJS Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-11-29T13:12:03Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit)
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
| `arrays.js` | 133.63 | [132.27, 135.34] | 164.98 | [163.06, 189.95] | **0.81x** | 3840 | 1808 |
| `branch_dense.js` | 56.09 | [55.28, 56.55] | 104.06 | [101.76, 105.79] | **0.54x** | 2880 | 1776 |
| `call_chain.js` | 64.48 | [64.01, 69.07] | 50.45 | [48.18, 51.41] | **1.28x** | 3088 | 1792 |
| `closures.js` | 44.78 | [43.93, 49.60] | 120.86 | [119.37, 124.08] | **0.37x** | 3440 | 1776 |
| `fib.js` | 26.24 | [25.92, 27.64] | 32.60 | [31.66, 33.28] | **0.80x** | 3056 | 1776 |
| `float_math.js` | 90.20 | [89.39, 90.91] | 132.88 | [130.23, 135.01] | **0.68x** | 2832 | 1776 |
| `global_reads.js` | 22.67 | [22.30, 23.47] | 24.07 | [23.90, 24.34] | **0.94x** | 2864 | 1776 |
| `int_loop.js` | 42.95 | [42.03, 43.85] | 68.64 | [63.07, 70.80] | **0.63x** | 2880 | 1776 |
| `objects.js` | 27.85 | [27.31, 28.82] | 31.85 | [30.94, 32.42] | **0.87x** | 3840 | 1792 |
| `scopes.js` | 24.66 | [24.45, 24.82] | 34.20 | [32.76, 34.87] | **0.72x** | 2816 | 1792 |
| `strings.js` | 8.27 | [8.14, 8.37] | 11.40 | [10.90, 11.58] | **0.73x** | 3056 | 1776 |

## 3. ZQJS Split-Phase & GC Benchmarks (`zig build bench-js -- --gc`)
```text
# bench-js: zig 0.17.1, aarch64-macos (apple_m4), fast, warmups=2, measured=11, smp_allocator
program	steps	allocated	peak	end	gc(m/M)	compile_med_ms	compile_min_ms	compile_max_ms	exec_med_ms	exec_min_ms	exec_max_ms	total_med_ms	total_min_ms	total_max_ms
bench/suite/js/arrays.js	55800013	92097078	469050	209618	214/0	0.022	0.013	0.035	130.247	129.593	131.943	130.293	129.624	131.985
bench/suite/js/branch_dense.js	23801249	862	862	862	0/0	0.013	0.013	0.014	53.806	53.709	53.934	53.822	53.725	53.950
bench/suite/js/call_chain.js	21000018	1736	1624	1624	0/0	0.010	0.009	0.013	41.777	41.592	41.858	41.791	41.608	41.871
bench/suite/js/closures.js	18000015	92001568	327872	297328	350/0	0.009	0.009	0.014	41.077	40.751	41.753	41.102	40.777	41.779
bench/suite/js/fib.js	9984482	806	806	806	0/0	0.004	0.004	0.007	23.493	23.460	23.537	23.500	23.466	23.546
bench/suite/js/float_math.js	46000020	1298	1186	1186	0/0	0.010	0.010	0.024	88.999	87.492	89.972	89.013	87.510	89.988
bench/suite/js/global_reads.js	11000022	874	874	874	0/0	0.010	0.006	0.028	20.637	19.830	21.070	20.672	19.860	21.079
bench/suite/js/int_loop.js	22000011	618	618	618	0/0	0.007	0.006	0.020	39.810	37.493	40.950	39.822	37.501	40.960
bench/suite/js/objects.js	7600020	40098474	381334	353734	152/0	0.012	0.012	0.013	23.932	23.633	24.136	23.956	23.657	24.159
bench/suite/js/scopes.js	12000013	622	622	622	0/0	0.006	0.006	0.007	21.838	21.796	21.990	21.846	21.805	21.999
bench/suite/js/strings.js	1400013	42714350	286696	253906	162/0	0.006	0.005	0.007	6.214	6.081	6.468	6.227	6.093	6.482
bench/gc/game_100k.js	27002127	394256600	34906634	34829234	1488/3	0.029	0.025	0.046	101.027	100.711	101.923	102.204	101.850	103.135
bench/gc/game_1m.js	26400727	494038868	344715862	344638388	1726/5	0.030	0.030	0.042	163.000	159.081	166.441	174.723	170.257	178.771
bench/gc/game_big_container.js	23402227	360281094	210958426	210720572	1217/4	0.034	0.032	0.043	107.529	106.906	110.222	115.703	114.928	118.027
bench/gc/game_big_dictionary.js	28606327	570895232	82931126	82822836	2029/4	0.035	0.034	0.039	190.137	187.950	191.678	194.608	192.354	196.359
bench/gc/game_growing.js	31503324	470640852	103782646	103716988	1745/5	0.030	0.029	0.033	126.231	125.811	126.560	130.180	129.703	130.392
```

## 4. ZQJS C-ABI Embedding Benchmarks (`zig build bench-c`, separate from QuickJS)
```text
js_to_c_native	runs=11	calls=1000000	med_ms=140.373	min_ms=133.711	max_ms=173.690	ns_per_call=140.4	calls_per_sec=7123877
host_js_c_js_roundtrip	runs=11	trips=100000	med_ms=29.488	min_ms=27.610	max_ms=32.014	ns_per_call=294.9	calls_per_sec=3391210
frame_loop_3600	runs=30	frames_per_run=3600	run_med_ms=62.367	run_p95_ms=63.267	run_min_ms=61.879	run_max_ms=89.674	frame_p50_us=17.00	frame_p95_us=18.00	frame_max_us=18888.00	outlier_run=13	outlier_frame=2090	outlier_cpu_us=33.21	heap_bytes=281946	handle_bytes=384	gc_minor=21	gc_major=1	max_gc_pause_us=28.00
```

## 5. Individual CLI Sample Timings (ms, alternating order)
- **`arrays.js`** (`zqjs->qjs`, alternating): zqjs=[135.34, 133.91, 133.90, 132.96, 135.34, 133.23, 132.27, 133.06, 133.63, 132.75, 133.73] | qjs=[163.73, 163.55, 189.95, 166.26, 164.89, 163.06, 165.52, 163.86, 165.03, 164.98, 169.98]
- **`branch_dense.js`** (`zqjs->qjs`, alternating): zqjs=[55.28, 56.55, 56.27, 55.54, 56.25, 56.09, 55.92, 56.39, 56.09, 55.96, 55.87] | qjs=[103.60, 104.57, 105.79, 104.03, 101.76, 104.06, 103.73, 104.46, 103.30, 105.04, 104.23]
- **`call_chain.js`** (`zqjs->qjs`, alternating): zqjs=[64.48, 64.09, 64.01, 66.28, 64.20, 64.46, 64.57, 69.07, 65.03, 65.08, 64.39] | qjs=[48.18, 51.30, 50.86, 50.89, 50.02, 49.81, 51.28, 50.18, 51.41, 50.17, 50.45]
- **`closures.js`** (`zqjs->qjs`, alternating): zqjs=[49.60, 44.98, 44.25, 44.62, 44.58, 45.03, 45.00, 44.89, 44.14, 44.78, 43.93] | qjs=[123.05, 120.63, 123.14, 124.08, 122.15, 119.80, 119.37, 121.32, 120.86, 120.17, 119.94]
- **`fib.js`** (`zqjs->qjs`, alternating): zqjs=[25.92, 26.07, 26.24, 26.99, 27.64, 25.97, 26.90, 26.04, 25.97, 26.93, 27.49] | qjs=[31.82, 32.14, 33.27, 33.28, 32.47, 32.72, 32.60, 31.66, 32.79, 32.45, 32.63]
- **`float_math.js`** (`zqjs->qjs`, alternating): zqjs=[89.87, 89.39, 90.48, 90.91, 90.74, 89.73, 90.20, 90.64, 90.63, 89.77, 89.70] | qjs=[132.88, 133.58, 130.23, 133.15, 132.99, 133.05, 135.01, 132.72, 132.65, 132.69, 132.69]
- **`global_reads.js`** (`zqjs->qjs`, alternating): zqjs=[22.50, 22.63, 22.60, 22.30, 22.98, 23.47, 22.90, 22.68, 22.67, 22.62, 22.68] | qjs=[24.13, 23.90, 24.05, 24.06, 24.07, 24.19, 24.31, 24.09, 24.01, 24.04, 24.34]
- **`int_loop.js`** (`zqjs->qjs`, alternating): zqjs=[43.66, 42.81, 43.85, 42.54, 42.20, 42.03, 42.95, 42.30, 43.46, 43.62, 43.61] | qjs=[70.80, 68.89, 69.26, 68.75, 67.07, 66.76, 63.07, 68.54, 68.16, 68.82, 68.64]
- **`objects.js`** (`zqjs->qjs`, alternating): zqjs=[28.79, 28.06, 27.31, 28.70, 28.56, 27.33, 28.82, 27.85, 27.66, 27.57, 27.55] | qjs=[32.13, 32.30, 30.94, 31.42, 31.85, 31.96, 31.41, 32.42, 31.18, 32.02, 31.27]
- **`scopes.js`** (`zqjs->qjs`, alternating): zqjs=[24.69, 24.82, 24.51, 24.55, 24.66, 24.74, 24.65, 24.81, 24.45, 24.71, 24.66] | qjs=[34.70, 32.76, 33.13, 34.87, 34.07, 33.24, 34.20, 32.87, 34.44, 34.28, 34.42]
- **`strings.js`** (`zqjs->qjs`, alternating): zqjs=[8.24, 8.34, 8.18, 8.35, 8.27, 8.37, 8.14, 8.17, 8.27, 8.19, 8.28] | qjs=[11.11, 10.90, 11.53, 11.45, 11.44, 11.48, 11.40, 11.58, 11.26, 11.02, 11.30]

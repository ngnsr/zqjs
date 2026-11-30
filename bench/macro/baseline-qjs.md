# ZQJS Macro Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-11-30T08:56:00Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'Battery Power' | lowpowermode         0
- **Zig:** `0.17.1` (`-Doptimize=ReleaseFast`, `smp_allocator`)
- **QuickJS CLI:** `/opt/homebrew/bin/qjs` — `QuickJS version 2026-06-04` (SHA-256: `2b189d0001afc5447329693dbaa8d23c790ab3f44d3f65fe6476ccf2b9559847`)
- **Protocol:** 2 warm-up + 11 alternating measured runs per CLI benchmark

## 1. Normalized Correctness Parity
| Benchmark | Rule | ZQJS | QuickJS | Node (ref) |
|---|---|---|---|---|
| `expr_eval.js` | `exact_int` | `4276956510` | `4276956510` | `4276956510` |
| `json_roundtrip.js` | `exact_int` | `2762838859` | `2762838859` | `2762838859` |
| `physics_tick.js` | `exact_int` | `2434733654` | `2434733654` | `2434733654` |
| `schema_validate.js` | `exact_int` | `884446005` | `884446005` | `884446005` |
| `template_render.js` | `exact_int` | `2475627009` | `2475627009` | `2475627009` |

## 2. CLI-to-CLI End-to-End Comparison (Startup + Parse + Compile + Run)
| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) |
|---|---:|---|---:|---|---:|---:|---:|
| `expr_eval.js` | 95.09 | [94.64, 96.27] | 127.91 | [127.04, 129.46] | **0.74x** | 4528 | 2016 |
| `json_roundtrip.js` | 134.31 | [133.35, 136.60] | 189.74 | [188.89, 197.94] | **0.71x** | 7840 | 1920 |
| `physics_tick.js` | 118.41 | [115.75, 121.14] | 112.70 | [111.12, 114.23] | **1.05x** | 6336 | 1936 |
| `schema_validate.js` | 183.77 | [181.63, 185.71] | 191.27 | [189.88, 193.03] | **0.96x** | 4544 | 1968 |
| `template_render.js` | 106.06 | [100.55, 108.73] | 110.26 | [109.31, 112.35] | **0.96x** | 4768 | 1984 |

## 3. Individual CLI Sample Timings (ms, alternating order)
- **`expr_eval.js`** (`zqjs->qjs`, alternating): zqjs=[95.09, 95.74, 96.27, 96.07, 94.99, 95.05, 94.64, 96.19, 95.61, 95.06, 94.93] | qjs=[127.90, 127.80, 127.76, 128.80, 128.28, 127.04, 129.46, 127.96, 127.91, 127.89, 127.95]
- **`json_roundtrip.js`** (`zqjs->qjs`, alternating): zqjs=[136.60, 135.96, 134.31, 134.28, 136.52, 134.25, 133.42, 134.85, 134.38, 133.35, 134.20] | qjs=[197.94, 193.41, 190.47, 189.54, 190.53, 190.69, 189.66, 189.74, 189.71, 188.89, 189.00]
- **`physics_tick.js`** (`zqjs->qjs`, alternating): zqjs=[118.41, 121.14, 116.60, 118.14, 119.26, 118.44, 115.79, 119.55, 115.75, 117.25, 119.34] | qjs=[113.84, 113.00, 112.91, 112.50, 111.36, 111.20, 114.23, 112.70, 111.53, 111.12, 112.70]
- **`schema_validate.js`** (`zqjs->qjs`, alternating): zqjs=[182.78, 184.59, 184.77, 185.28, 183.77, 183.33, 182.58, 184.78, 181.63, 185.71, 183.44] | qjs=[190.15, 192.78, 193.03, 192.42, 190.31, 190.45, 191.33, 192.90, 189.88, 191.18, 191.27]
- **`template_render.js`** (`zqjs->qjs`, alternating): zqjs=[106.60, 106.71, 106.06, 108.73, 106.83, 100.99, 100.55, 106.06, 102.73, 104.04, 100.96] | qjs=[110.10, 109.55, 111.08, 112.35, 110.42, 109.43, 109.86, 109.31, 112.11, 110.99, 110.26]

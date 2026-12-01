# ZQJS Macro Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-12-01T23:38:54Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'AC Power' | lowpowermode         0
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
| `expr_eval.js` | 97.41 | [95.97, 100.53] | 130.08 | [128.75, 135.78] | **0.75x** | 4560 | 2896 |
| `json_roundtrip.js` | 95.17 | [94.64, 99.51] | 191.61 | [189.85, 206.32] | **0.50x** | 5296 | 2624 |
| `physics_tick.js` | 115.80 | [113.02, 119.13] | 114.93 | [113.85, 141.33] | **1.01x** | 5328 | 2720 |
| `schema_validate.js` | 173.69 | [171.56, 177.06] | 192.75 | [190.79, 194.25] | **0.90x** | 4512 | 2144 |
| `template_render.js` | 100.00 | [98.89, 120.37] | 111.26 | [109.04, 115.31] | **0.90x** | 5648 | 2464 |

## 3. Individual CLI Sample Timings (ms, alternating order)
- **`expr_eval.js`** (`zqjs->qjs`, alternating): zqjs=[97.91, 97.46, 97.75, 97.41, 97.60, 97.28, 100.53, 96.25, 96.20, 96.79, 95.97] | qjs=[135.78, 131.89, 131.80, 128.75, 129.27, 131.98, 130.08, 130.01, 129.88, 129.45, 130.46]
- **`json_roundtrip.js`** (`zqjs->qjs`, alternating): zqjs=[95.12, 99.51, 94.77, 95.60, 98.69, 95.09, 95.17, 96.11, 96.35, 94.96, 94.64] | qjs=[195.04, 191.51, 190.13, 189.85, 192.97, 206.32, 193.82, 191.61, 189.99, 191.81, 191.07]
- **`physics_tick.js`** (`zqjs->qjs`, alternating): zqjs=[116.16, 113.67, 116.99, 113.02, 114.85, 114.27, 113.18, 115.80, 117.06, 117.33, 119.13] | qjs=[115.37, 114.61, 114.21, 114.93, 115.26, 114.66, 113.85, 114.89, 141.33, 116.25, 118.77]
- **`schema_validate.js`** (`zqjs->qjs`, alternating): zqjs=[173.69, 177.06, 173.87, 173.94, 172.81, 173.71, 171.92, 171.56, 174.08, 172.40, 172.95] | qjs=[193.60, 193.99, 192.75, 193.17, 193.64, 192.52, 192.60, 194.25, 191.99, 192.51, 190.79]
- **`template_render.js`** (`zqjs->qjs`, alternating): zqjs=[99.04, 98.89, 99.48, 120.37, 101.77, 100.10, 101.74, 99.74, 100.86, 100.00, 99.86] | qjs=[110.88, 109.04, 115.31, 112.32, 113.09, 113.12, 110.34, 110.59, 111.26, 110.94, 112.19]

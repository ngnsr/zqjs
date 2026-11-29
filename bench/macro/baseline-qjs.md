# ZQJS Macro Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-11-29T13:12:26Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit)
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
| `expr_eval.js` | 134.59 | [131.93, 138.23] | 129.11 | [126.73, 131.31] | **1.04x** | 4512 | 2768 |
| `json_roundtrip.js` | 154.46 | [152.19, 158.69] | 189.40 | [187.63, 191.97] | **0.82x** | 5808 | 2464 |
| `physics_tick.js` | 130.87 | [129.52, 136.41] | 112.26 | [111.47, 114.32] | **1.17x** | 7104 | 1936 |
| `schema_validate.js` | 207.88 | [205.54, 214.28] | 191.16 | [189.26, 259.67] | **1.09x** | 4464 | 1904 |
| `template_render.js` | 130.15 | [129.55, 132.85] | 110.24 | [108.46, 117.83] | **1.18x** | 9088 | 2096 |

## 3. Individual CLI Sample Timings (ms, alternating order)
- **`expr_eval.js`** (`zqjs->qjs`, alternating): zqjs=[138.23, 134.90, 133.65, 134.88, 132.29, 135.39, 132.22, 133.31, 131.93, 134.59, 136.90] | qjs=[130.01, 129.90, 131.31, 130.40, 126.73, 128.03, 127.42, 127.63, 127.16, 129.11, 129.37]
- **`json_roundtrip.js`** (`zqjs->qjs`, alternating): zqjs=[154.71, 155.58, 154.26, 154.29, 153.48, 152.19, 158.46, 154.46, 153.74, 156.62, 158.69] | qjs=[190.28, 188.16, 188.78, 191.97, 187.70, 187.63, 190.73, 189.47, 189.94, 189.40, 188.99]
- **`physics_tick.js`** (`zqjs->qjs`, alternating): zqjs=[130.20, 130.87, 130.31, 131.79, 130.93, 130.62, 130.56, 129.52, 131.87, 136.41, 132.37] | qjs=[111.90, 111.89, 112.97, 112.39, 112.26, 111.96, 111.78, 111.47, 114.26, 114.32, 114.10]
- **`schema_validate.js`** (`zqjs->qjs`, alternating): zqjs=[207.61, 206.31, 206.21, 207.88, 214.28, 205.78, 205.54, 212.87, 209.59, 210.09, 209.32] | qjs=[191.48, 191.16, 190.64, 190.56, 190.31, 191.11, 192.52, 259.67, 192.84, 189.26, 191.42]
- **`template_render.js`** (`zqjs->qjs`, alternating): zqjs=[130.75, 130.40, 129.55, 131.34, 129.95, 129.58, 132.85, 130.82, 130.15, 130.11, 129.82] | qjs=[110.91, 108.64, 117.83, 110.12, 113.29, 110.24, 110.11, 110.47, 109.43, 112.51, 108.46]

# ZQJS Holdout Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-12-01T23:39:20Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'AC Power' | lowpowermode         0
- **Zig:** `0.17.1` (`-Doptimize=ReleaseFast`, `smp_allocator`)
- **QuickJS CLI:** `/opt/homebrew/bin/qjs` — `QuickJS version 2026-06-04` (SHA-256: `2b189d0001afc5447329693dbaa8d23c790ab3f44d3f65fe6476ccf2b9559847`)
- **Protocol:** 2 warm-up + 11 alternating measured runs per CLI benchmark

## 1. Normalized Correctness Parity
| Benchmark | Rule | ZQJS | QuickJS | Node (ref) |
|---|---|---|---|---|
| `async_pipeline.js` | `exact_int` | `3971723373` | `3971723373` | `3971723373` |
| `binary_codec.js` | `exact_int` | `2586806468` | `N/A (unsupported)` | `2586806468` |
| `ecs_classes.js` | `exact_int` | `3643252077` | `3643252077` | `3643252077` |
| `iter_pipeline.js` | `exact_int` | `3504960456` | `3504960456` | `3504960456` |
| `pathfind_grid.js` | `exact_int` | `2420900025` | `2420900025` | `2420900025` |
| `reactive_proxy.js` | `exact_int` | `109521416` | `109521416` | `109521416` |

## 2. CLI-to-CLI End-to-End Comparison (Startup + Parse + Compile + Run)
| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) |
|---|---:|---|---:|---|---:|---:|---:|
| `async_pipeline.js` | 70.59 | [69.91, 71.62] | 135.96 | [135.52, 137.02] | **0.52x** | 21440 | 2272 |
| `binary_codec.js` | 73.53 | [73.06, 73.86] | - | - | - | 4384 | - |
| `ecs_classes.js` | 54.20 | [53.84, 58.26] | 32.07 | [31.60, 33.27] | **1.69x** | 4064 | 2000 |
| `iter_pipeline.js` | 59.06 | [58.53, 82.53] | 50.88 | [50.37, 64.24] | **1.16x** | 4960 | 2144 |
| `pathfind_grid.js` | 95.03 | [94.25, 104.74] | 85.23 | [84.82, 94.25] | **1.12x** | 4560 | 2704 |
| `reactive_proxy.js` | 57.01 | [56.42, 57.49] | 48.43 | [47.86, 49.77] | **1.18x** | 11024 | 2160 |

## 3. Individual CLI Sample Timings (ms, alternating order)
- **`async_pipeline.js`** (`zqjs->qjs`, alternating): zqjs=[70.73, 70.43, 70.41, 70.93, 70.02, 71.62, 70.97, 71.02, 70.59, 70.31, 69.91] | qjs=[136.27, 135.67, 135.83, 137.02, 136.00, 135.86, 135.76, 135.97, 135.52, 136.13, 135.96]
- **`binary_codec.js`** (`zqjs`, alternating): zqjs=[73.18, 73.31, 73.51, 73.72, 73.53, 73.68, 73.86, 73.06, 73.71, 73.20, 73.70]
- **`ecs_classes.js`** (`zqjs->qjs`, alternating): zqjs=[55.60, 56.07, 58.26, 54.25, 54.20, 54.23, 54.13, 53.84, 53.85, 53.99, 54.17] | qjs=[31.60, 31.83, 33.27, 32.36, 31.94, 32.07, 31.92, 31.87, 32.62, 32.43, 32.29]
- **`iter_pipeline.js`** (`zqjs->qjs`, alternating): zqjs=[58.84, 58.88, 58.53, 59.40, 58.78, 82.53, 63.87, 59.11, 58.63, 60.28, 59.06] | qjs=[50.59, 51.01, 50.47, 50.85, 50.61, 50.88, 51.28, 51.15, 50.37, 64.24, 51.38]
- **`pathfind_grid.js`** (`zqjs->qjs`, alternating): zqjs=[94.93, 96.23, 95.02, 104.74, 99.46, 102.50, 94.66, 94.25, 95.37, 95.03, 95.03] | qjs=[84.95, 85.01, 94.25, 93.66, 89.36, 90.67, 85.76, 85.23, 85.09, 85.05, 84.82]
- **`reactive_proxy.js`** (`zqjs->qjs`, alternating): zqjs=[56.76, 57.09, 57.49, 57.41, 56.78, 56.42, 57.01, 57.24, 56.78, 57.42, 56.69] | qjs=[48.43, 48.88, 47.86, 48.19, 48.49, 47.90, 48.79, 49.77, 48.27, 48.89, 48.16]

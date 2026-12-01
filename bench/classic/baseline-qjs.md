# ZQJS Classic Performance Baseline

## Environment & Pinning
- **Date (UTC):** 2026-12-01T23:39:08Z
- **Host:** Darwin arm64 (macOS-15.8.3-arm64-arm-64bit-Mach-O)
- **Power:** Now drawing from 'AC Power' | lowpowermode         0
- **Zig:** `0.17.1` (`-Doptimize=ReleaseFast`, `smp_allocator`)
- **QuickJS CLI:** `/opt/homebrew/bin/qjs` — `QuickJS version 2026-06-04` (SHA-256: `2b189d0001afc5447329693dbaa8d23c790ab3f44d3f65fe6476ccf2b9559847`)
- **Protocol:** 2 warm-up + 11 alternating measured runs per CLI benchmark

## 1. Normalized Correctness Parity
| Benchmark | Rule | ZQJS | QuickJS | Node (ref) |
|---|---|---|---|---|
| `crypto_sha256.js` | `exact_int` | `3821690764` | `3821690764` | `3821690764` |
| `deltablue.js` | `exact_int` | `269369445` | `269369445` | `269369445` |
| `raytrace.js` | `exact_int` | `4211102898` | `4211102898` | `4211102898` |
| `richards.js` | `exact_int` | `1264284253` | `1264284253` | `1264284253` |
| `splay.js` | `exact_int` | `2070556224` | `2070556224` | `2070556224` |

## 2. CLI-to-CLI End-to-End Comparison (Startup + Parse + Compile + Run)
| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) |
|---|---:|---|---:|---|---:|---:|---:|
| `crypto_sha256.js` | 123.02 | [122.25, 123.76] | 90.13 | [89.36, 91.77] | **1.36x** | 4096 | 1936 |
| `deltablue.js` | 82.66 | [81.74, 88.96] | 72.09 | [71.74, 95.83] | **1.15x** | 4992 | 3168 |
| `raytrace.js` | 82.21 | [81.19, 85.47] | 96.53 | [95.06, 111.33] | **0.85x** | 4608 | 1984 |
| `richards.js` | 100.78 | [99.89, 114.39] | 88.22 | [87.08, 108.89] | **1.14x** | 4016 | 2000 |
| `splay.js` | 57.13 | [56.39, 59.57] | 70.18 | [68.95, 78.14] | **0.81x** | 51552 | 19440 |

## 3. Individual CLI Sample Timings (ms, alternating order)
- **`crypto_sha256.js`** (`zqjs->qjs`, alternating): zqjs=[123.24, 123.66, 123.34, 122.54, 122.25, 123.76, 123.02, 123.71, 122.86, 122.52, 122.30] | qjs=[90.13, 90.55, 89.77, 89.44, 91.77, 90.00, 90.70, 89.91, 90.80, 91.09, 89.36]
- **`deltablue.js`** (`zqjs->qjs`, alternating): zqjs=[82.93, 88.96, 84.68, 82.77, 82.39, 82.09, 82.66, 83.16, 81.74, 82.42, 82.44] | qjs=[95.83, 94.47, 72.09, 71.91, 72.01, 71.74, 73.02, 71.82, 72.14, 72.10, 71.77]
- **`raytrace.js`** (`zqjs->qjs`, alternating): zqjs=[84.52, 85.47, 84.41, 81.70, 82.21, 81.19, 81.79, 81.80, 82.30, 82.44, 81.70] | qjs=[101.26, 101.14, 99.42, 96.97, 95.39, 95.14, 111.33, 95.13, 96.11, 96.53, 95.06]
- **`richards.js`** (`zqjs->qjs`, alternating): zqjs=[103.99, 101.23, 100.06, 100.78, 99.89, 101.08, 100.77, 100.77, 114.39, 100.25, 108.06] | qjs=[88.41, 88.26, 87.08, 87.59, 87.71, 88.04, 88.22, 87.36, 108.89, 89.39, 96.42]
- **`splay.js`** (`zqjs->qjs`, alternating): zqjs=[58.17, 57.13, 59.57, 57.05, 57.64, 56.71, 56.65, 56.39, 57.98, 56.68, 57.36] | qjs=[72.25, 70.94, 78.14, 71.82, 69.74, 69.24, 70.18, 68.95, 69.35, 69.99, 71.00]

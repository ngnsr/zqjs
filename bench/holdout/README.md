# Holdout Benchmarks (`bench/holdout/`)

Modern JavaScript workloads covering subsystems not represented in `bench/suite/` or `bench/macro/`: binary codecs, async/microtask pipelines, `Proxy`/`Reflect` reactivity, ES6 classes with `#private` fields and accessors, generators with ES2025 `Iterator.prototype` helpers, and typed-array A*/Dijkstra pathfinding.

## Train vs. Holdout Policy

To prevent overfitting optimizations to a fixed micro/macro suite:

- **Train suites (`bench/suite/`, `bench/macro/`, `bench/gc/`):** Use freely during day-to-day performance engineering, profiling, and A/B tuning.
- **Holdout suite (`bench/holdout/`):** **Never tune directly against holdout benchmarks.** Do not iterate on heuristics, inline caches, GC thresholds, or bytecode patterns using holdout timings as feedback. Run `bench/holdout/` **only at release checkpoints** (or major milestone audits) to measure genuine generalization and catch regressions on unoptimized modern-JS workloads.

## Conventions

Each workload:
- Is completely self-contained with no external dependencies.
- Uses a deterministic seeded PRNG in JS (no `Date.now` or `Math.random`).
- Prints a single `RESULT <checksum>` line that must match identically across `zqjs --engine=vm`, `zqjs --engine=treewalk`, `qjs`, and `node`.
- Targets ~80–200 ms on a `ReleaseFast` `zqjs` VM build.

## Workloads

| File | Models |
|---|---|
| `binary_codec.js` | Binary packet encode/decode using `ArrayBuffer`, `DataView`, `Uint8Array`, `Float32Array`, `TextEncoder`, and `TextDecoder` |
| `async_pipeline.js` | Batched `async`/`await` + `Promise.all` + `try/catch` retry microtask pipeline |
| `reactive_proxy.js` | Vue/MobX-style reactive dependency graph using `Proxy`, `Reflect`, `WeakMap`, and `Set` |
| `ecs_classes.js` | ES6 `class`/`extends`/`super`, `#private` fields/methods, and `get`/`set` accessors |
| `iter_pipeline.js` | `function*`, `yield*` delegation, and ES2025 `Iterator.prototype.{map,filter,take,reduce}` chains |
| `pathfind_grid.js` | A* and Dijkstra grid pathfinding using `Int32Array`, binary min-heap, `Map`, and `Set` |

## Running (Release Checkpoints Only)

```sh
zig build cli -Doptimize=ReleaseFast
for f in bench/holdout/*.js; do
  echo "=== $f ==="
  ./zig-out/bin/zqjs --engine=vm "$f"
  ./zig-out/bin/zqjs --engine=treewalk "$f"
  node "$f"
done
```

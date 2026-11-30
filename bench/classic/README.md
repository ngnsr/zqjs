# Classic Benchmarks (`bench/classic/`)

Clean-room Apache-2.0 implementations of five classic JavaScript engine benchmarks covering polymorphic dispatch, constraint solving, generational GC / write barriers, OOP floating-point math, and 32-bit bitwise cryptography.

Each workload:
- Uses deterministic inputs and a seeded PRNG where needed (no `Date.now` or `Math.random`, no external dependencies).
- Prints a single `RESULT <checksum>` line that must match identically across `node`, `zqjs --engine=vm`, and `zqjs --engine=treewalk`.
- Targets ~80–200 ms on a `ReleaseFast` `zqjs` build.

## Workloads

| File | Models |
|---|---|
| `richards.js` | Martin Richards OS task-scheduler simulator (idle, worker, handler A/B, device A/B tasks, packet queues, polymorphic dispatch, `switch` state machine, linked lists) |
| `deltablue.js` | DeltaBlue incremental constraint solver (`Strength`, `Variable`, `UnaryConstraint`, `BinaryConstraint`, `StayConstraint`, `EditConstraint`, `ScaleConstraint`, `EqualityConstraint`, `Planner`, `Plan`, chain & projection tests) |
| `splay.js` | Splay tree GC and write-barrier stress (4,000-node tree with nested payload objects, repeated insert/remove/splay rounds stressing generational GC and old→young write barriers) |
| `raytrace.js` | OOP vector/sphere/plane raytracer (`Vec3`, `Rgb`, polymorphic `Sphere`/`Plane`, shadows, Blinn-Phong diffuse/specular shading, and recursive reflections) |
| `crypto_sha256.js` | Pure-JS FIPS 180-4 SHA-256 (`Uint32Array`/`Uint8Array` + heavy 32-bit bitwise shifts, rotates, and XORs over deterministic buffers) |

## Running

Run a single workload directly:
```sh
zig build cli -Doptimize=ReleaseFast
./zig-out/bin/zqjs --engine=vm bench/classic/richards.js
./zig-out/bin/zqjs --engine=treewalk bench/classic/richards.js
node bench/classic/richards.js
```

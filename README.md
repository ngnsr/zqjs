# zqjs

A fast, embeddable, zero-dependency JavaScript engine written from scratch in Zig — lexer, parser, resolver, bytecode compiler & verifier, NaN-boxed stack VM with Shapes and inline caches, generational garbage collector, interactive REPL, Zig embedding API, and C11 ABI.

Designed for host-controlled scripting (games, plugins, tools, sandboxed automation) where deterministic limits, small footprint, and portable interpreter performance (no JIT / no RWX memory) matter.

**[Try it in your browser →](https://ngnsr.github.io/zqjs/)** The playground runs the engine as WebAssembly, with both engines (VM and tree-walker), step/heap limits, live AST and bytecode views, shareable links, and an optional Vim mode.

## Highlights

- **Faster than QuickJS (`0.73×` geomean over 16 core benchmarks, `0.84×` across all 26 QuickJS-comparable benchmarks; `0.70×` on 11 micro, `0.79×` on 5 real-world workloads):** Pure bytecode interpreter (no JIT / no RWX) with 8-byte NaN-boxed values, 64-byte frames, Shapes (hidden classes), inline caches, slab-pooled heap allocation, and fused superinstructions.
- **Zero dependencies & compact footprint:** Pure Zig (`0.17.1`), `2.7 MB` stripped `ReleaseFast` CLI (`1.8 MB` `ReleaseSmall`). Embedders (`@import("zqjs")` / `libzqjs.a`) link only the engine.
- **Modern JavaScript (ES2025 core):** Classes & private fields, closures, generators, `async`/`await`, ES Modules, `BigInt`, `Symbol`, `Proxy`/`Reflect`, `Map`/`Set`/`WeakMap`/`WeakSet`, `ArrayBuffer`/`TypedArray` (incl. `Float16Array`)/`DataView`, `RegExp`, `Date`, `Promise`, `JSON`, `structuredClone`, and ES2026 `Math.sumPrecise` ([LANGUAGE.md](LANGUAGE.md)).
- **Explicit Compatibility Contract & Test262 Verified:** Unsupported features report `Unsupported(<feature>)` cleanly instead of silently misbehaving. Verified against **39,951 Test262 tests** (**`36,942` PASS** — `94.85%` of all `built-ins` tests, `90.69%` of `language`, **`92.47%`** overall, **`99.45%`** of applicable tests, **0 parse failures / 0 crashes / 0 internal errors / 0 timeouts** — [TEST262.md](TEST262.md)).
- **Generational GC & Hard Sandboxing:** Non-moving generational GC (~0.06 ms p95 minor pauses at 100k–1M live objects), cooperative step slicing, and hard caps on heap, call depth, stack, strings, and `BigInt` ([GC_DESIGN.md](GC_DESIGN.md)).
- **Embeddable, Debuggable & Interactive:** Opaque Zig API, C11 ABI (`include/zqjs.h`), bytecode inspector/debugger (`src/debug/`), differential tree-walker oracle (`--engine=treewalk`), and an interactive REPL with syntax highlighting, `Tab` completion, and `Ctrl-R` history.

```js
// ZQJS prints: 6765 hi box:3 0,1,b,a
function fib(n) { if (n < 2) return n; return fib(n - 1) + fib(n - 2); }
const base = { describe() { return this.kind + ':' + this.size; } };
const box = Object.create(base); box.kind = 'box'; box.size = 3;
const greet = (function () { const word = 'hi'; return function () { return word; }; })();
print(fib(20), greet(), box.describe(), Object.keys({ b: 1, a: 2, 1: 3, 0: 4 }));
```

---

## Performance vs QuickJS

CLI-to-CLI end-to-end medians (startup + parse + compile + execute, 11 alternating runs, MacBook Air Apple M4, macOS arm64, AC power, Zig `0.17.1` `ReleaseFast`, QuickJS `2026-06-04`; faster engine **bolded** per row; full methodology and raw samples in [bench/suite/baseline-qjs.md](bench/suite/baseline-qjs.md) and [PERF_PLAN.md](PERF_PLAN.md)):

| Benchmark | ZQJS med | QuickJS med | Ratio (`zqjs/qjs`) |
|---|---:|---:|---:|
| `closures.js` | **44.2 ms** | 124.4 ms | **`0.36×`** (2.8× faster) |
| `branch_dense.js` | **56.9 ms** | 105.1 ms | **`0.54×`** (46% faster) |
| `int_loop.js` | **39.7 ms** | 68.0 ms | **`0.58×`** (42% faster) |
| `scopes.js` | **23.9 ms** | 35.9 ms | **`0.67×`** (33% faster) |
| `float_math.js` | **95.0 ms** | 135.4 ms | **`0.70×`** (30% faster) |
| `fib.js` | **25.2 ms** | 33.8 ms | **`0.74×`** (26% faster) |
| `strings.js` | **9.3 ms** | 12.0 ms | **`0.78×`** (22% faster) |
| `arrays.js` | **138.6 ms** | 166.0 ms | **`0.83×`** (17% faster) |
| `global_reads.js` | **21.8 ms** | 25.4 ms | **`0.86×`** (14% faster) |
| `objects.js` | **28.6 ms** | 32.7 ms | **`0.88×`** (12% faster) |
| `call_chain.js` | 53.0 ms | **51.3 ms** | `1.03×` (3% slower) |
| **Geometric mean** | — | — | **`0.70×`** |

Real-world workloads ([bench/macro/](bench/macro/README.md): JSON round-trips, an expression interpreter, schema validation, template rendering, a physics loop; results checked against QuickJS and Node; raw samples in [bench/macro/baseline-qjs.md](bench/macro/baseline-qjs.md)):

| Benchmark | ZQJS med | QuickJS med | Ratio (`zqjs/qjs`) |
|---|---:|---:|---:|
| `json_roundtrip.js` | **95.2 ms** | 191.6 ms | **`0.50×`** (2.0× faster) |
| `expr_eval.js` | **97.4 ms** | 130.1 ms | **`0.75×`** (25% faster) |
| `schema_validate.js` | **173.7 ms** | 192.8 ms | **`0.90×`** (10% faster) |
| `template_render.js` | **100.0 ms** | 111.3 ms | **`0.90×`** (10% faster) |
| `physics_tick.js` | 115.8 ms | **114.9 ms** | `1.01×` (parity) |
| **Geometric mean** | — | — | **`0.79×`** |

Classic JS engine benchmarks ([bench/classic/](bench/classic/README.md), raw samples in [bench/classic/baseline-qjs.md](bench/classic/baseline-qjs.md)) and modern-JS holdout workloads ([bench/holdout/](bench/holdout/README.md), raw samples in [bench/holdout/baseline-qjs.md](bench/holdout/baseline-qjs.md)):
- **Classic (`1.04×` geomean):** `splay.js` **`0.81×`** (`57.1 ms` vs `70.2 ms`), `raytrace.js` **`0.85×`** (`82.2 ms` vs `96.5 ms`), `richards.js` `1.14×`, `deltablue.js` `1.15×`, `crypto_sha256.js` `1.36×`.
- **Holdout (`1.06×` geomean over 5 QJS-supported workloads):** `async_pipeline.js` **`0.52×`** (`70.6 ms` vs `136.0 ms`), `pathfind_grid.js` `1.12×`, `iter_pipeline.js` `1.16×`, `reactive_proxy.js` `1.18×`, `ecs_classes.js` `1.69×`, plus `binary_codec.js` `73.5 ms` *(QuickJS lacks `TextEncoder`)*.

**C-ABI embedding throughput (`zig build bench-c`):**
- `js_to_c_native`: **~6.95M calls/s** (~144 ns/call)
- `host_js_c_js_roundtrip`: **~3.39M round-trips/s** (~295 ns/trip)
- `frame_loop_3600` (3,600 game frames): **`17.0 µs` p50** / `18.0 µs` p95 per frame, `134.6 KB` heap (`17` minor / `1` major GC)

---

## Compatibility & Intentional Restrictions

ZQJS implements a clean, modern subset of ECMAScript with an explicit, testable contract ([LANGUAGE.md](LANGUAGE.md)):

| Outcome | Guarantee |
|---|---|
| **`ok`** | Matches Node 26 stdout and uncaught exception *name* |
| **`SyntaxError`** | Node 26 also rejects the program with a `SyntaxError` |
| **`Unsupported(id)`** | Explicitly outside ZQJS (terminates immediately; uncatchable, never silently wrong) |
| **`LimitExceeded(limit)`** | Configured resource limit hit (terminates immediately; uncatchable) |

Legacy sloppy-mode hazards are **intentionally excluded** by design rather than partially emulated:
- `with`, `eval` / `Function(...)`, legacy octals, and huge sparse array gaps (`>= 2^20`).
- Standard built-ins outside ZQJS's scope (e.g. `Intl`, `Temporal`, `Atomics`, `SharedArrayBuffer`, `WeakRef`, `FinalizationRegistry`) report `Unsupported(builtin)` naming the exact identifier.

See [LANGUAGE.md](LANGUAGE.md) for the complete specification and [TEST262.md](TEST262.md) for the full 39,951-test conformance breakdown.

---

## Install

Prebuilt CLI binaries and C embedding archives (`libzqjs.a` / `zqjs.lib` + `include/zqjs.h`) are published on [GitHub Releases](https://github.com/ngnsr/zqjs/releases) for macOS (`arm64`, `x86_64`), Linux (`x86_64`, `arm64` static), Windows (`x86_64`), and `wasm32-wasi`.

```sh
# macOS / Linux (verifies SHA-256, installs to ~/.local/bin)
curl -fsSL https://raw.githubusercontent.com/ngnsr/zqjs/main/install.sh | sh

# Optional: pin a version or custom directory
curl -fsSL https://raw.githubusercontent.com/ngnsr/zqjs/main/install.sh | ZQJS_VERSION=v0.2.2 ZQJS_INSTALL=/usr/local/bin sh
```

## Build from Source

### Requirements

- **Zig `0.17.1` exactly** (enforced by `build.zig`; see `DESIGN_DECISIONS.md` D17).
- **Optional (dev/golden checks only):** Node `26.x` and Python 3 (stdlib only) for `zig build check-goldens`, `tools/bench_compare.py`, and `tools/test262.py`. Not required to build, embed, or run `zig build test`.

## Usage

```sh
# Build
zig build                                        # ReleaseSafe (default) CLI + libzqjs.a + include/zqjs.h
zig build cli -Doptimize=ReleaseFast -Dstrip=true # 2.7 MB stripped fast CLI
zig build cli -Doptimize=ReleaseSmall            # 1.8 MB auto-stripped compact CLI

# Run scripts & REPL
zig-out/bin/zqjs                                 # start interactive REPL (--repl, --no-color)
zig-out/bin/zqjs program.js                      # run script (--max-steps N, 0 = unlimited)
zig-out/bin/zqjs --module app.mjs                # run ES module (.mjs auto-enables --module)
zig-out/bin/zqjs -e "print(0.1 + 0.2);"
zig-out/bin/zqjs --dump-ast -e "let x = 1;"
zig-out/bin/zqjs --dump-bytecode -e "let x = 1; x += 2;"
zig-out/bin/zqjs --trace -e "print(1 + 2);"      # instruction + operand stack trace
zig-out/bin/zqjs --engine=treewalk program.js    # run on the reference interpreter

# Test & verify
zig build test --summary all                     # defaults to ReleaseSafe
zig build test -Dgc-stress -Dstack-stress --summary all
zig build gc-mutants                             # deliberately broken GC builds must be caught
zig build check-goldens                          # verify syntax/diff goldens against Node 26
zig build test --fuzz=100K -Dtest-filter="fuzz: frontend"

# Benchmarks
zig build bench-js                               # split-phase VM benchmarks (bench/suite/js/)
zig build bench-js -- --gc                       # include 100k/1M-object game GC workloads
zig build bench-c                                # C-ABI embedding benchmarks
python3 tools/bench_compare.py                   # CLI-to-CLI comparison vs QuickJS (Python 3.10+)
python3 tools/bench_compare.py --suite macro     # real-world workloads (bench/macro/), also checked against Node
python3 tools/bench_compare.py --suite classic   # classic JS engine benchmarks (bench/classic/)
python3 tools/bench_compare.py --suite holdout   # modern-JS holdout workloads (bench/holdout/)
zig build gc-report                              # detailed GC pause & allocation-rate report

# Examples
zig build example                                # Zig embedding API example (examples/embed.zig)
zig build plugin-host                            # C11 multi-plugin host (examples/plugin_host.c)
```

---

## Embedding

### Zig API (`@import("zqjs")`)
ZQJS exposes an opaque, GC-safe embedding API ([EMBEDDING.md](EMBEDDING.md)) designed for host-controlled loops:
- **Private internals:** `Runtime`, `Program`, `Execution`, and generational `Handle`s keep the VM, stack, and GC private.
- **Cooperative slicing & hard caps:** run scripts in bounded step slices per frame under cumulative step/heap/stack limits.
- **Errors over panics:** all syntax, runtime, and limit failures return Zig errors and non-allocating UTF-8 `Failure` records.

### C11 ABI (`include/zqjs.h`, `libzqjs.a`)
```sh
zig build -Doptimize=ReleaseFast -Dstrip=true
cc -std=c11 -Izig-out/include examples/c_embed.c zig-out/lib/libzqjs.a -lpthread -o c_embed
./c_embed
```

```c
#include "zqjs.h"
#include <stdio.h>
#include <string.h>

static bool on_print(void *ctx, const char *bytes, size_t len) {
    (void)ctx;
    return fwrite(bytes, 1, len, stdout) == len;
}

int main(void) {
    if ((zqjs_abi_version() >> 16) != ZQJS_ABI_MAJOR) return 1;
    zqjs_options opts = zqjs_options_default();
    opts.output_fn = on_print;

    zqjs_runtime *rt = NULL;
    if (zqjs_runtime_create(&opts, &rt) != ZQJS_OK) return 1;

    const char *src = "print('hello from C');";
    zqjs_program *prog = NULL;
    zqjs_diagnostic diag;
    if (zqjs_runtime_compile(rt, "app.js", 6, src, strlen(src), &diag, &prog) == ZQJS_OK) {
        zqjs_failure fail;
        zqjs_runtime_run(rt, prog, &fail);
        zqjs_program_destroy(prog);
    }
    zqjs_runtime_destroy(rt);
    return 0;
}
```

For a C11 multi-plugin cooperative host, see [examples/plugin_host.c](examples/plugin_host.c) (`zig build plugin-host`). For a standalone C11 Raylib game demo with live `game.js` hot-reload and step-budget sandboxing, see [zqjs-raylib](https://github.com/ngnsr/zqjs-raylib).

---

## Documents

- [EMBEDDING.md](EMBEDDING.md) — Zig & C11 embedding API (lifecycle, handles, step slices, modules, errors)
- [LANGUAGE.md](LANGUAGE.md) — supported JavaScript subset and Node compatibility contract
- [TEST262.md](TEST262.md) — ECMAScript Test262 conformance runner and results (39,951 executed tests, `36,942` PASS, `99.45%` applicable)
- [PERF_PLAN.md](PERF_PLAN.md) — performance architecture, M52–M69 progression (`0.71×` QuickJS geomean, 11/11 faster), and why JIT is deferred
- [ARCHITECTURE.md](ARCHITECTURE.md) — module layout and ownership
- [GC_DESIGN.md](GC_DESIGN.md) — generational collector, card tables, ephemerons, and verification
- [DESIGN_DECISIONS.md](DESIGN_DECISIONS.md) — architectural decision log (D1–D89)
- [ROADMAP.md](ROADMAP.md) — milestone history (M1–M59) and remaining work
- [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) — licenses of ported code (musl/Arm `pow`)

---

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Third-party attributions (including the MIT-licensed musl/Arm `pow` port) are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

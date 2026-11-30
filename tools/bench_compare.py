#!/usr/bin/env python3
"""Reproducible ZQJS vs QuickJS CLI-to-CLI & ZQJS embedding benchmark runner."""

import sys

if sys.version_info < (3, 10):
    sys.exit(
        f"Error: Python 3.10+ is required (found {sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro})."
    )

import argparse
import hashlib
import math
import platform
import shutil
import statistics
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MICRO_DIR = ROOT / "bench" / "suite" / "js"
MACRO_DIR = ROOT / "bench" / "macro"
CLASSIC_DIR = ROOT / "bench" / "classic"
HOLDOUT_DIR = ROOT / "bench" / "holdout"
DEFAULT_MICRO_OUT = ROOT / "bench" / "suite" / "baseline-qjs.md"
DEFAULT_MACRO_OUT = ROOT / "bench" / "macro" / "baseline-qjs.md"
DEFAULT_CLASSIC_OUT = ROOT / "bench" / "classic" / "baseline-qjs.md"
DEFAULT_HOLDOUT_OUT = ROOT / "bench" / "holdout" / "baseline-qjs.md"

DEFAULT_WARMUPS = 2
DEFAULT_RUNS = 11

# Explicit per-benchmark result comparison rules (no blanket tolerance).
BENCH_RULES = {
    "int_loop.js": "exact_int",
    "branch_dense.js": "exact_int",
    "float_math.js": "float_finite_exact",
    "fib.js": "exact_int",
    "call_chain.js": "exact_int",
    "closures.js": "exact_int",
    "scopes.js": "exact_int",
    "global_reads.js": "exact_int",
    "objects.js": "exact_int",
    "arrays.js": "exact_int",
    "strings.js": "exact_int",
}


def parse_args(argv=None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Reproducible ZQJS vs QuickJS CLI-to-CLI & ZQJS embedding benchmark runner."
    )
    parser.add_argument(
        "--suite",
        choices=["micro", "macro", "classic", "holdout", "all"],
        default="micro",
        help="Benchmark suite to run (default: micro).",
    )
    parser.add_argument(
        "--runs",
        type=int,
        default=DEFAULT_RUNS,
        help=f"Measured runs per benchmark (default: {DEFAULT_RUNS}).",
    )
    parser.add_argument(
        "--warmups",
        type=int,
        default=DEFAULT_WARMUPS,
        help=f"Warm-up runs per benchmark (default: {DEFAULT_WARMUPS}).",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=None,
        help=(
            "Output markdown report path "
            "(default: bench/suite/baseline-qjs.md for micro/all, "
            "bench/macro/baseline-qjs.md for macro, "
            "bench/classic/baseline-qjs.md for classic, "
            "bench/holdout/baseline-qjs.md for holdout)."
        ),
    )
    parser.add_argument(
        "--no-build",
        action="store_true",
        help="Reuse existing zig-out/bin/zqjs instead of running zig build.",
    )
    parser.add_argument(
        "--jitless",
        action="store_true",
        help="Also run `node --jitless` (V8 Ignition pure interpreter) alongside zqjs/qjs and include its ratio.",
    )
    parser.add_argument(
        "--filter",
        default=None,
        help="Only run benchmark scripts whose filename contains this substring (skips embedding harnesses).",
    )
    args = parser.parse_args(argv)
    if args.runs < 1:
        parser.error("--runs must be >= 1")
    if args.warmups < 0:
        parser.error("--warmups must be >= 0")
    return args


def run_cmd(argv, capture=True):
    return subprocess.run(argv, cwd=ROOT, text=True, capture_output=capture, check=True)


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        while chunk := f.read(65536):
            h.update(chunk)
    return h.hexdigest()


def parse_result(stdout: str, name: str) -> str:
    lines = [ln.strip() for ln in stdout.strip().splitlines() if ln.strip()]
    for ln in reversed(lines):
        if ln.startswith("RESULT "):
            return ln[len("RESULT "):].strip()
    raise RuntimeError(f"{name}: missing 'RESULT ...' line in output: {stdout!r}")


def check_parity(rule: str, z_val: str, q_val: str, name: str, peer_label: str = "qjs") -> None:
    if rule == "exact_int":
        if int(z_val) != int(q_val):
            raise RuntimeError(f"{name} parity mismatch: zqjs={z_val!r} {peer_label}={q_val!r}")
    elif rule == "float_finite_exact":
        zf = float(z_val)
        qf = float(q_val)
        if not (math.isfinite(zf) and math.isfinite(qf)):
            raise RuntimeError(f"{name} non-finite result: zqjs={z_val!r} {peer_label}={q_val!r}")
        if (z_val.startswith("-0") != q_val.startswith("-0")) and zf == 0.0:
            raise RuntimeError(f"{name} -0 sign mismatch: zqjs={z_val!r} {peer_label}={q_val!r}")
        if not math.isclose(zf, qf, rel_tol=1e-12, abs_tol=0.0):
            raise RuntimeError(f"{name} float mismatch: zqjs={z_val!r} {peer_label}={q_val!r}")
    else:
        if z_val != q_val:
            raise RuntimeError(f"{name} parity mismatch: zqjs={z_val!r} {peer_label}={q_val!r}")


def time_argv(argv: list[str], label: str) -> float:
    t0 = time.perf_counter_ns()
    res = subprocess.run(argv, cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    dt = (time.perf_counter_ns() - t0) / 1e6
    if res.returncode != 0:
        raise RuntimeError(f"{label} failed ({res.returncode}): {res.stderr}")
    return dt


def time_cli(exe: str, script: Path) -> float:
    return time_argv([exe, str(script)], f"{exe} {script}")


def node_eval_argv(node_path: str, script: Path, jitless: bool = False) -> list[str]:
    argv = [node_path]
    if jitless:
        argv.append("--jitless")
    argv.extend(["-e", f"const print = console.log;\n{script.read_text()}"])
    return argv


def measure_rss_mac(argv) -> int | None:
    if platform.system() != "Darwin":
        return None
    res = subprocess.run(["/usr/bin/time", "-l", *argv], cwd=ROOT, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    for ln in res.stderr.splitlines():
        if "maximum resident set size" in ln:
            return int(ln.strip().split()[0])
    return None


def main(argv=None) -> None:
    args = parse_args(argv)

    default_out_by_suite = {
        "micro": DEFAULT_MICRO_OUT,
        "all": DEFAULT_MICRO_OUT,
        "macro": DEFAULT_MACRO_OUT,
        "classic": DEFAULT_CLASSIC_OUT,
        "holdout": DEFAULT_HOLDOUT_OUT,
    }
    out_path = args.out if args.out is not None else default_out_by_suite[args.suite]

    zqjs_bin_path = ROOT / "zig-out" / "bin" / "zqjs"
    if args.no_build:
        if not zqjs_bin_path.is_file():
            raise RuntimeError(f"--no-build specified, but {zqjs_bin_path} does not exist")
    else:
        print("[bench] Building ReleaseFast CLI + bench-js + bench-c...")
        run_cmd(["zig", "build", "-Doptimize=ReleaseFast"], capture=False)

    zqjs_bin = str(zqjs_bin_path)
    qjs_path = shutil.which("qjs")
    node_path = shutil.which("node")

    if not qjs_path and not args.jitless:
        raise RuntimeError("qjs not found in PATH")
    if args.jitless and not node_path:
        raise RuntimeError("node not found in PATH (required for --jitless)")
    if not qjs_path and args.jitless:
        print("[bench] Warning: qjs not found in PATH; benchmarking zqjs vs node --jitless only.", file=sys.stderr)

    qjs_ver = None
    qjs_sha = None
    if qjs_path:
        qjs_ver = subprocess.run(
            [qjs_path, "--help"], capture_output=True, text=True
        ).stdout.splitlines()[0].strip()
        qjs_sha = sha256_file(Path(qjs_path))
    node_ver = run_cmd([node_path, "--version"]).stdout.strip() if node_path else None
    zig_ver = run_cmd(["zig", "version"]).stdout.strip()

    power_info = "unknown"
    if platform.system() == "Darwin":
        batt = subprocess.run(["pmset", "-g", "batt"], capture_output=True, text=True).stdout.strip().splitlines()
        lpm = subprocess.run(["pmset", "-g"], capture_output=True, text=True).stdout
        lpm_line = next((ln.strip() for ln in lpm.splitlines() if "lowpowermode" in ln), "lowpowermode: ?")
        power_info = f"{batt[0] if batt else '?'} | {lpm_line}"

    scripts: list[tuple[Path, bool]] = []
    if args.suite in ("micro", "all"):
        scripts.extend((s, False) for s in sorted(MICRO_DIR.glob("*.js")))
    if args.suite in ("macro", "all"):
        scripts.extend((s, True) for s in sorted(MACRO_DIR.glob("*.js")))
    if args.suite == "classic":
        scripts.extend((s, False) for s in sorted(CLASSIC_DIR.glob("*.js")))
    if args.suite == "holdout":
        scripts.extend((s, False) for s in sorted(HOLDOUT_DIR.glob("*.js")))
    if args.filter:
        scripts = [(s, is_macro) for s, is_macro in scripts if args.filter in s.name]

    if not scripts:
        raise RuntimeError(f"No benchmark scripts found for suite={args.suite!r}, filter={args.filter!r}")

    require_node_parity = any(is_macro for _, is_macro in scripts) or args.suite in ("classic", "holdout")
    if require_node_parity and not node_path:
        raise RuntimeError(f"node not found in PATH (required for {args.suite} parity check)")

    # 1. Correctness parity check
    peers = []
    if qjs_path:
        peers.append("qjs")
    if args.jitless:
        peers.append("node --jitless")
    elif args.suite in ("macro", "classic", "holdout", "all"):
        peers.append("node")
    print(f"[bench] Checking normalized result parity (zqjs vs {' vs '.join(peers)})...")
    parity_rows = []
    qjs_ok: set[Path] = set()
    for s, is_macro in scripts:
        rule = BENCH_RULES.get(s.name, "exact_int")
        z_out = parse_result(run_cmd([zqjs_bin, str(s)]).stdout, s.name)
        q_out = "-"
        if qjs_path:
            qr = subprocess.run([qjs_path, str(s)], cwd=ROOT, capture_output=True, text=True)
            if qr.returncode == 0:
                q_out = parse_result(qr.stdout, s.name)
                check_parity(rule, z_out, q_out, s.name, peer_label="qjs")
                qjs_ok.add(s)
            elif args.suite == "holdout" and node_path:
                err_line = next((ln.strip() for ln in qr.stderr.splitlines() if ln.strip()), f"exit {qr.returncode}")
                print(
                    f"[bench] Warning: qjs unsupported for {s.name} ({err_line}); skipping qjs timing.",
                    file=sys.stderr,
                )
                q_out = "N/A (unsupported)"
            else:
                raise RuntimeError(f"{s.name}: qjs failed ({qr.returncode}): {qr.stderr}")
        need_node = is_macro or args.suite in ("classic", "holdout") or args.jitless
        n_out = "-"
        if node_path:
            nr = subprocess.run(
                node_eval_argv(node_path, s, jitless=args.jitless), capture_output=True, text=True
            )
            if nr.returncode == 0:
                n_out = parse_result(nr.stdout, s.name)
            elif need_node:
                raise RuntimeError(f"{s.name}: node failed ({nr.returncode}): {nr.stderr}")
        if need_node:
            check_parity(rule, z_out, n_out, s.name, peer_label="node --jitless" if args.jitless else "node")
        label = f"macro/{s.name}" if (args.suite == "all" and is_macro) else s.name
        parity_rows.append((label, rule, z_out, q_out, n_out))

    # 2. Alternating / rotated CLI-to-CLI timings
    print("[bench] Running alternating CLI-to-CLI benchmarks...")
    cli_rows = []
    raw_samples = []
    for s, is_macro in scripts:
        engines: list[tuple[str, list[str]]] = [("zqjs", [zqjs_bin, str(s)])]
        if qjs_path and s in qjs_ok:
            engines.append(("qjs", [qjs_path, str(s)]))
        if args.jitless:
            assert node_path is not None
            engines.append(("node_jitless", node_eval_argv(node_path, s, jitless=True)))

        for _ in range(args.warmups):
            for eng_name, eng_argv in engines:
                time_argv(eng_argv, f"{eng_name} {s.name}")

        timings: dict[str, list[float]] = {name: [] for name, _ in engines}
        order = []
        n_eng = len(engines)
        for i in range(args.runs):
            rot = engines[i % n_eng :] + engines[: i % n_eng]
            order.append("->".join(name for name, _ in rot))
            for eng_name, eng_argv in rot:
                timings[eng_name].append(time_argv(eng_argv, f"{eng_name} {s.name}"))

        z_times = timings["zqjs"]
        q_times = timings.get("qjs")
        n_times = timings.get("node_jitless")

        z_med = statistics.median(z_times)
        q_med = statistics.median(q_times) if q_times else None
        n_med = statistics.median(n_times) if n_times else None

        z_rss = measure_rss_mac([zqjs_bin, str(s)])
        q_rss = measure_rss_mac([qjs_path, str(s)]) if q_times else None
        n_rss = measure_rss_mac(engines[-1][1]) if args.jitless else None

        label = f"macro/{s.name}" if (args.suite == "all" and is_macro) else s.name
        cli_rows.append(
            (
                label,
                z_med,
                min(z_times),
                max(z_times),
                q_med,
                min(q_times) if q_times else None,
                max(q_times) if q_times else None,
                (z_med / q_med) if q_med else None,
                n_med,
                min(n_times) if n_times else None,
                max(n_times) if n_times else None,
                (z_med / n_med) if n_med else None,
                z_rss,
                q_rss,
                n_rss,
            )
        )
        raw_samples.append((label, order, z_times, q_times, n_times))

    run_embedding = args.suite in ("micro", "all") and not args.filter
    if run_embedding:
        # 3. Split-phase ZQJS harness + GC workloads
        print("[bench] Running zig build bench-js -- --gc...")
        bench_js_out = run_cmd(["zig", "build", "bench-js", "--", "--gc"]).stdout.strip()

        # 4. ZQJS C-ABI embedding harness
        print("[bench] Running zig build bench-c...")
        bench_c_out = run_cmd(["zig", "build", "bench-c"]).stdout.strip()

    # Write baseline report
    title_by_suite = {
        "micro": "# ZQJS Performance Baseline",
        "all": "# ZQJS Performance Baseline",
        "macro": "# ZQJS Macro Performance Baseline",
        "classic": "# ZQJS Classic Performance Baseline",
        "holdout": "# ZQJS Holdout Performance Baseline",
    }
    title = title_by_suite[args.suite]
    proto_suffix = "; 30x3,600 runs for C frame loop" if run_embedding else ""
    qjs_env_line = (
        f"- **QuickJS CLI:** `{qjs_path}` — `{qjs_ver}` (SHA-256: `{qjs_sha}`)"
        if qjs_path
        else "- **QuickJS CLI:** not installed (skipped with `--jitless`)"
    )
    lines = [
        title,
        "",
        "## Environment & Pinning",
        f"- **Date (UTC):** {time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}",
        f"- **Host:** {platform.system()} {platform.machine()} ({platform.platform()})",
        f"- **Power:** {power_info}",
        f"- **Zig:** `{zig_ver}` (`-Doptimize=ReleaseFast`, `smp_allocator`)",
        qjs_env_line,
    ]
    if args.jitless:
        lines.append(f"- **Node (`--jitless`):** `{node_path}` — `{node_ver}` (V8 Ignition pure interpreter)")
    lines += [
        f"- **Protocol:** {args.warmups} warm-up + {args.runs} alternating measured runs per CLI benchmark{proto_suffix}",
        "",
        "## 1. Normalized Correctness Parity",
        f"| Benchmark | Rule | ZQJS | QuickJS | {'Node --jitless' if args.jitless else 'Node (ref)'} |",
        "|---|---|---|---|---|",
    ]
    for name, rule, zv, qv, nv in parity_rows:
        lines.append(f"| `{name}` | `{rule}` | `{zv}` | `{qv}` | `{nv}` |")

    table_lines: list[str] = [
        "",
        "## 2. CLI-to-CLI End-to-End Comparison (Startup + Parse + Compile + Run)",
    ]
    if args.jitless:
        table_lines += [
            "| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | Node `--jitless` med (ms) | Node `--jitless` [min, max] | Ratio (`zqjs/node-jitless`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) | Node `--jitless` RSS (KiB) |",
            "|---|---:|---|---:|---|---:|---:|---|---:|---:|---:|---:|",
        ]
    else:
        table_lines += [
            "| Benchmark | ZQJS med (ms) | ZQJS [min, max] | QuickJS med (ms) | QuickJS [min, max] | Ratio (`zqjs/qjs`) | ZQJS RSS (KiB) | QuickJS RSS (KiB) |",
            "|---|---:|---|---:|---|---:|---:|---:|",
        ]
    for name, zm, zlo, zhi, qm, qlo, qhi, q_ratio, nm, nlo, nhi, n_ratio, zrss, qrss, nrss in cli_rows:
        z_kib = f"{zrss // 1024}" if zrss else "-"
        q_kib = f"{qrss // 1024}" if qrss else "-"
        q_med_s = f"{qm:.2f}" if qm is not None else "-"
        q_rng_s = f"[{qlo:.2f}, {qhi:.2f}]" if (qlo is not None and qhi is not None) else "-"
        q_rat_s = f"**{q_ratio:.2f}x**" if q_ratio is not None else "-"
        if args.jitless:
            n_kib = f"{nrss // 1024}" if nrss else "-"
            assert nm is not None and nlo is not None and nhi is not None and n_ratio is not None
            table_lines.append(
                f"| `{name}` | {zm:.2f} | [{zlo:.2f}, {zhi:.2f}] | {q_med_s} | {q_rng_s} | {q_rat_s} "
                f"| {nm:.2f} | [{nlo:.2f}, {nhi:.2f}] | **{n_ratio:.2f}x** | {z_kib} | {q_kib} | {n_kib} |"
            )
        else:
            table_lines.append(
                f"| `{name}` | {zm:.2f} | [{zlo:.2f}, {zhi:.2f}] | {q_med_s} | {q_rng_s} | {q_rat_s} | {z_kib} | {q_kib} |"
            )
    lines.extend(table_lines)

    if run_embedding:
        lines += [
            "",
            "## 3. ZQJS Split-Phase & GC Benchmarks (`zig build bench-js -- --gc`)",
            "```text",
            bench_js_out,
            "```",
            "",
            "## 4. ZQJS C-ABI Embedding Benchmarks (`zig build bench-c`, separate from QuickJS)",
            "```text",
            bench_c_out,
            "```",
            "",
            "## 5. Individual CLI Sample Timings (ms, alternating order)",
        ]
    else:
        lines += [
            "",
            "## 3. Individual CLI Sample Timings (ms, alternating order)",
        ]

    for name, order, zt, qt, nt in raw_samples:
        parts = [f"zqjs=[{', '.join(f'{v:.2f}' for v in zt)}]"]
        if qt is not None:
            parts.append(f"qjs=[{', '.join(f'{v:.2f}' for v in qt)}]")
        if nt is not None:
            parts.append(f"node_jitless=[{', '.join(f'{v:.2f}' for v in nt)}]")
        lines.append(f"- **`{name}`** (`{order[0]}`, alternating): {' | '.join(parts)}")

    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_text("\n".join(lines) + "\n")
    print(f"[bench] Wrote {out_path}")
    print("\n".join(table_lines[2:]))


if __name__ == "__main__":
    main()

#!/usr/bin/env python3
"""Inspect Vm.runLoopInner machine code in a ReleaseFast zqjs binary.

Reports per-instantiation .text byte size, instruction count, prologue stack-frame
size (`sub rsp` / `sub sp`), and stack spill/reload instruction counts, and supports
`--compare BASE CAND` to flag register-pressure and code-size regressions.

Uses `llvm-objdump` or `objdump` when available (macOS arm64 & Linux x86_64/aarch64),
with an automatic ELF64 + `libLLVM` fallback when neither binary is installed.
Python 3 standard library only.
"""

from __future__ import annotations

import sys

if sys.version_info < (3, 10):
    sys.exit(
        f"Error: Python 3.10+ is required (found {sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro})."
    )

import argparse
import ctypes
import ctypes.util
import dataclasses
import glob
import json
import re
import shutil
import struct
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_BINARY = ROOT / "zig-out" / "bin" / "zqjs"
DEFAULT_SYMBOL = "Vm.runLoopInner"


@dataclasses.dataclass
class Instruction:
    addr: int
    size: int
    mnemonic: str
    operands: str


@dataclasses.dataclass
class FunctionMetrics:
    symbol: str
    arch: str
    text_bytes: int
    insns: int
    frame_bytes: int
    spills: int
    reloads: int

    @property
    def total_stack(self) -> int:
        return self.spills + self.reloads


@dataclasses.dataclass
class BinaryReport:
    path: str
    arch: str
    backend: str
    functions: list[FunctionMetrics]


# ---------------------------------------------------------------------------
# Instruction analysis (x86_64 Intel/AT&T and aarch64/arm64)
# ---------------------------------------------------------------------------

_X86_PROLOGUE_STOP = re.compile(r"^(?:call|jmp|j[a-z]+|ret|ud2|int3)\b")
_ARM64_PROLOGUE_STOP = re.compile(r"^(?:b|bl|blr|br|ret|cbz|cbnz|tbz|tbnz|b\.[a-z]+)\b")

_X86_INTEL_SUB_RSP = re.compile(r"^rsp\s*,\s*(0x[0-9a-fA-F]+|\d+)$")
_X86_ATT_SUB_RSP = re.compile(r"^\$(0x[0-9a-fA-F]+|\d+)\s*,\s*%rsp$")
_ARM64_SUB_SP = re.compile(
    r"^sp\s*,\s*sp\s*,\s*#(0x[0-9a-fA-F]+|\d+)(?:\s*,\s*lsl\s*#(0x[0-9a-fA-F]+|\d+))?$"
)
_ARM64_PREINDEX_SP = re.compile(r"\[\s*sp\s*,\s*#-(0x[0-9a-fA-F]+|\d+)\s*\]!")

_X86_INTEL_STACK_MEM = re.compile(r"\[(?:rbp|rsp)(?:\s*[+-]\s*[^\]]+)?\]")
_X86_ATT_STACK_MEM = re.compile(r"(?:^|[^a-zA-Z0-9_])-?(?:0x[0-9a-fA-F]+|\d+)?\(%r(?:bp|sp)\)")

_ARM64_STACK_MEM = re.compile(r"\[\s*(?:sp|x29|fp)(?:\s*,\s*#-?(?:0x[0-9a-fA-F]+|\d+))?\s*\]")
_ARM64_WRITEBACK = re.compile(r"\]!|\]\s*,\s*#")
_ARM64_STORES = frozenset({"str", "strb", "strh", "stur", "sturb", "sturh", "stp", "stnp"})
_ARM64_LOADS = frozenset(
    {
        "ldr",
        "ldrb",
        "ldrh",
        "ldrsb",
        "ldrsh",
        "ldrsw",
        "ldur",
        "ldurb",
        "ldurh",
        "ldursb",
        "ldursh",
        "ldursw",
        "ldp",
        "ldnp",
    }
)


def _parse_int(token: str) -> int:
    return int(token, 16) if token.lower().startswith("0x") else int(token, 10)


def _split_operands(operands: str) -> list[str]:
    """Split assembly operands on top-level commas (outside [...] and (...))."""
    if not operands:
        return []
    parts: list[str] = []
    depth = 0
    start = 0
    for idx, ch in enumerate(operands):
        if ch in "[({":
            depth += 1
        elif ch in "])}":
            depth = max(0, depth - 1)
        elif ch == "," and depth == 0:
            parts.append(operands[start:idx].strip())
            start = idx + 1
    tail = operands[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def _strip_comment(operands: str) -> str:
    for marker in ("#", ";", "//"):
        if marker == "#":
            # In arm64/AT&T, '#' starts immediates; only strip '# ' comments with leading space.
            pos = operands.find(" # ")
            if pos != -1:
                operands = operands[:pos]
        else:
            pos = operands.find(marker)
            if pos != -1:
                operands = operands[:pos]
    return operands.strip()


def analyze_instructions(symbol: str, arch: str, insns: list[Instruction], text_bytes: int) -> FunctionMetrics:
    frame_bytes = 0
    spills = 0
    reloads = 0

    is_arm64 = arch in ("aarch64", "arm64")
    in_prologue = True

    for idx, insn in enumerate(insns):
        mnem = insn.mnemonic.lower()
        ops = _strip_comment(insn.operands)

        if in_prologue:
            if idx >= 24 or (
                _ARM64_PROLOGUE_STOP.match(mnem) if is_arm64 else _X86_PROLOGUE_STOP.match(mnem)
            ):
                in_prologue = False
            else:
                if is_arm64:
                    if mnem == "sub":
                        m = _ARM64_SUB_SP.match(ops.lower())
                        if m:
                            imm = _parse_int(m.group(1))
                            shift = _parse_int(m.group(2)) if m.group(2) else 0
                            frame_bytes += imm << shift
                    elif mnem in ("stp", "str"):
                        m = _ARM64_PREINDEX_SP.search(ops.lower())
                        if m:
                            frame_bytes += _parse_int(m.group(1))
                else:
                    if mnem in ("sub", "subq"):
                        m = _X86_INTEL_SUB_RSP.match(ops.lower())
                        if m:
                            frame_bytes += _parse_int(m.group(1))
                        else:
                            m = _X86_ATT_SUB_RSP.match(ops.lower())
                            if m:
                                frame_bytes += _parse_int(m.group(1))

        # Stack spill / reload counting
        if is_arm64:
            if not _ARM64_STACK_MEM.search(ops.lower()):
                continue
            # Exclude prologue/epilogue callee-save pre/post-indexed frame adjustments.
            if _ARM64_WRITEBACK.search(ops):
                continue
            if mnem in _ARM64_STORES:
                spills += 1
            elif mnem in _ARM64_LOADS:
                reloads += 1
        else:
            if mnem.startswith(("lea", "push", "pop")):
                continue
            ops_low = ops.lower()
            is_att = "%" in ops_low
            if is_att:
                if not _X86_ATT_STACK_MEM.search(ops_low):
                    continue
                parts = _split_operands(ops_low)
                if not parts:
                    continue
                if mnem.startswith(("cmp", "test", "ucomi", "comi", "vcomi", "vucomi")):
                    reloads += 1
                else:
                    if _X86_ATT_STACK_MEM.search(parts[-1]):
                        spills += 1
                    elif any(_X86_ATT_STACK_MEM.search(p) for p in parts[:-1]):
                        reloads += 1
            else:
                if not _X86_INTEL_STACK_MEM.search(ops_low):
                    continue
                parts = _split_operands(ops_low)
                if not parts:
                    continue
                if mnem.startswith(("cmp", "test", "ucomi", "comi", "vcomi", "vucomi")):
                    reloads += 1
                else:
                    if _X86_INTEL_STACK_MEM.search(parts[0]):
                        spills += 1
                    elif any(_X86_INTEL_STACK_MEM.search(p) for p in parts[1:]):
                        reloads += 1

    return FunctionMetrics(
        symbol=symbol,
        arch=arch,
        text_bytes=text_bytes,
        insns=len(insns),
        frame_bytes=frame_bytes,
        spills=spills,
        reloads=reloads,
    )


# ---------------------------------------------------------------------------
# Backend 1: llvm-objdump / objdump
# ---------------------------------------------------------------------------

_FUNC_HEADER_RE = re.compile(r"^([0-9a-fA-F]+)\s+<([^>]+)>:\s*$")
_INSN_BYTES_RE = re.compile(
    r"^\s*([0-9a-fA-F]+):\s+((?:[0-9a-fA-F]{2}\s+)+|[0-9a-fA-F]{8}\s+)\s*([a-zA-Z][a-zA-Z0-9_.]*)(?:\s+(.*))?$"
)
_INSN_NOBYTES_RE = re.compile(r"^\s*([0-9a-fA-F]+):\s+([a-zA-Z][a-zA-Z0-9_.]*)(?:\s+(.*))?$")


def _find_objdump(override: str | None) -> tuple[str, bool] | None:
    candidates = [override] if override else ["llvm-objdump", "objdump"]
    for cand in candidates:
        if not cand:
            continue
        path = shutil.which(cand)
        if not path:
            if override:
                raise RuntimeError(f"--objdump tool not found: {override}")
            continue
        ver = subprocess.run([path, "--version"], capture_output=True, text=True)
        out = (ver.stdout + ver.stderr).lower()
        is_llvm = "llvm" in out or "apple" in out
        return path, is_llvm
    return None


def _detect_arch_objdump(tool: str, binary: Path) -> str:
    res = subprocess.run([tool, "-f", str(binary)], capture_output=True, text=True)
    text = (res.stdout + "\n" + res.stderr).lower()
    if "aarch64" in text or "arm64" in text:
        return "aarch64"
    if "x86-64" in text or "x86_64" in text or "amd64" in text:
        return "x86_64"
    return "unknown"


def _list_matching_symbols_objdump(tool: str, is_llvm: bool, binary: Path, pattern: str) -> dict[str, int | None]:
    flag = "--syms" if is_llvm else "-t"
    res = subprocess.run([tool, flag, str(binary)], capture_output=True, text=True)
    if res.returncode != 0 and is_llvm:
        res = subprocess.run([tool, "-t", str(binary)], capture_output=True, text=True)
    if res.returncode != 0:
        return {}

    matches: dict[str, int | None] = {}
    for line in res.stdout.splitlines():
        if pattern not in line:
            continue
        parts = line.split()
        if not parts:
            continue
        sym_name = parts[-1]
        if pattern not in sym_name:
            continue
        # ELF `objdump -t` has hex size as second-to-last column (e.g. `... .text 000000000000644a sym`).
        sym_size: int | None = None
        if len(parts) >= 2 and re.fullmatch(r"[0-9a-fA-F]{4,16}", parts[-2]):
            try:
                val = int(parts[-2], 16)
                if val > 0:
                    sym_size = val
            except ValueError:
                pass
        matches.setdefault(sym_name, sym_size)
    return matches


def _parse_objdump_disasm(lines, pattern: str, arch: str, sym_sizes: dict[str, int | None]) -> list[FunctionMetrics]:
    results: list[FunctionMetrics] = []
    cur_sym: str | None = None
    cur_start: int | None = None
    cur_insns: list[Instruction] = []

    def flush() -> None:
        nonlocal cur_sym, cur_start, cur_insns
        if cur_sym is None or not cur_insns:
            cur_sym = None
            cur_start = None
            cur_insns = []
            return
        known_size = sym_sizes.get(cur_sym)
        if known_size:
            text_bytes = known_size
        else:
            last = cur_insns[-1]
            start_addr = cur_start if cur_start is not None else cur_insns[0].addr
            text_bytes = (last.addr + last.size) - start_addr
        results.append(analyze_instructions(cur_sym, arch, cur_insns, text_bytes))
        cur_sym = None
        cur_start = None
        cur_insns = []

    for raw in lines:
        line = raw.rstrip("\r\n")
        m_hdr = _FUNC_HEADER_RE.match(line)
        if m_hdr:
            flush()
            addr = int(m_hdr.group(1), 16)
            sym = m_hdr.group(2)
            if pattern in sym:
                cur_sym = sym
                cur_start = addr
                cur_insns = []
            continue
        if cur_sym is None:
            continue
        m_insn = _INSN_BYTES_RE.match(line)
        if m_insn:
            addr = int(m_insn.group(1), 16)
            raw_hex = m_insn.group(2).strip()
            if " " in raw_hex:
                insn_size = len(raw_hex.split())
            else:
                insn_size = len(raw_hex) // 2
            cur_insns.append(
                Instruction(
                    addr=addr,
                    size=insn_size,
                    mnemonic=m_insn.group(3),
                    operands=(m_insn.group(4) or "").strip(),
                )
            )
            continue
        m_no = _INSN_NOBYTES_RE.match(line)
        if m_no:
            addr = int(m_no.group(1), 16)
            cur_insns.append(
                Instruction(
                    addr=addr,
                    size=4 if arch in ("aarch64", "arm64") else 1,
                    mnemonic=m_no.group(2),
                    operands=(m_no.group(3) or "").strip(),
                )
            )

    flush()
    return results


def _inspect_with_objdump(binary: Path, pattern: str, tool: str, is_llvm: bool) -> BinaryReport:
    arch = _detect_arch_objdump(tool, binary)
    sym_sizes = _list_matching_symbols_objdump(tool, is_llvm, binary, pattern)
    backend_name = Path(tool).name

    disasm_lines: list[str] | None = None
    if sym_sizes:
        if is_llvm:
            cmd = [tool, "-d", f"--disassemble-symbols={','.join(sym_sizes.keys())}"]
            if arch == "x86_64":
                cmd.append("--x86-asm-syntax=intel")
            cmd.append(str(binary))
            res = subprocess.run(cmd, capture_output=True, text=True)
            if res.returncode == 0 and res.stdout.strip():
                disasm_lines = res.stdout.splitlines()
        else:
            collected: list[str] = []
            ok = True
            for sym in sym_sizes:
                cmd = [tool, "-d", f"--disassemble={sym}"]
                if arch == "x86_64":
                    cmd.extend(["-M", "intel"])
                cmd.append(str(binary))
                res = subprocess.run(cmd, capture_output=True, text=True)
                if res.returncode != 0:
                    ok = False
                    break
                collected.extend(res.stdout.splitlines())
            if ok and collected:
                disasm_lines = collected

    if disasm_lines is not None:
        funcs = _parse_objdump_disasm(disasm_lines, pattern, arch, sym_sizes)
    else:
        cmd = [tool, "-d"]
        if arch == "x86_64":
            cmd.extend(["--x86-asm-syntax=intel"] if is_llvm else ["-M", "intel"])
        cmd.append(str(binary))
        proc = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        assert proc.stdout is not None
        funcs = _parse_objdump_disasm(proc.stdout, pattern, arch, sym_sizes)
        _, stderr = proc.communicate()
        if proc.returncode != 0:
            raise RuntimeError(f"{tool} failed ({proc.returncode}): {stderr.strip()}")

    return BinaryReport(path=str(binary), arch=arch, backend=backend_name, functions=funcs)


# ---------------------------------------------------------------------------
# Backend 2: ELF64 + libLLVM C Disassembler fallback (when objdump is absent)
# ---------------------------------------------------------------------------

_ELF_MACHINES = {62: "x86_64", 183: "aarch64"}


def _find_libllvm() -> str | None:
    candidates: list[str] = []
    for root_dir in ("/usr/lib", "/usr/local/lib", "/lib"):
        candidates.extend(glob.glob(f"{root_dir}/**/libLLVM*.so*", recursive=True))
    # Prefer versioned libLLVM-XX.so over symlinks if multiple exist; sort descending for newest.
    candidates = sorted(set(candidates), reverse=True)
    for path in candidates:
        try:
            lib = ctypes.CDLL(path)
            if hasattr(lib, "LLVMCreateDisasm") and hasattr(lib, "LLVMDisasmInstruction"):
                return path
        except OSError:
            continue
    found = ctypes.util.find_library("LLVM")
    if found:
        return found
    return None


def _read_elf64_symbols(data: bytes, pattern: str) -> tuple[str, list[tuple[str, int, int, int]]]:
    if len(data) < 64 or data[:4] != b"\x7fELF":
        raise RuntimeError("Fallback disassembler only supports 64-bit ELF binaries; install objdump or llvm-objdump.")
    if data[4] != 2 or data[5] != 1:
        raise RuntimeError("Fallback disassembler only supports little-endian 64-bit ELF binaries.")

    (e_machine,) = struct.unpack_from("<H", data, 18)
    arch = _ELF_MACHINES.get(e_machine)
    if not arch:
        raise RuntimeError(f"Unsupported ELF e_machine={e_machine} for libLLVM fallback.")

    (e_shoff,) = struct.unpack_from("<Q", data, 40)
    e_shentsize, e_shnum, _ = struct.unpack_from("<HHH", data, 58)
    sections = [
        struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize)
        for i in range(e_shnum)
    ]

    def read_cstr(tab_off: int, idx: int) -> str:
        end = data.index(b"\x00", tab_off + idx)
        return data[tab_off + idx : end].decode("utf-8", errors="replace")

    matches: list[tuple[str, int, int, int]] = []
    seen: set[tuple[str, int]] = set()
    for sec in sections:
        sh_type, sh_offset, sh_size, sh_link, sh_entsize = sec[1], sec[4], sec[5], sec[6], sec[9]
        if sh_type not in (2, 11) or sh_entsize == 0:  # SHT_SYMTAB / SHT_DYNSYM
            continue
        strtab_off = sections[sh_link][4]
        for j in range(sh_size // sh_entsize):
            st_name, st_info, _, st_shndx, st_value, st_size = struct.unpack_from(
                "<IBBHQQ", data, sh_offset + j * sh_entsize
            )
            if st_size == 0 or st_shndx == 0 or st_shndx >= len(sections):
                continue
            sym_type = st_info & 0xF
            if sym_type not in (0, 2):  # STT_NOTYPE or STT_FUNC
                continue
            name = read_cstr(strtab_off, st_name)
            if pattern in name and (name, st_value) not in seen:
                seen.add((name, st_value))
                target_sec = sections[st_shndx]
                file_off = target_sec[4] + (st_value - target_sec[3])
                matches.append((name, st_value, file_off, st_size))
    return arch, matches


def _inspect_with_libllvm(binary: Path, pattern: str) -> BinaryReport:
    lib_path = _find_libllvm()
    if not lib_path:
        raise RuntimeError(
            "Neither `llvm-objdump`, `objdump`, nor `libLLVM` was found. "
            "Install binutils or LLVM (or pass `--objdump PATH`)."
        )

    data = binary.read_bytes()
    arch, sym_entries = _read_elf64_symbols(data, pattern)

    lib = ctypes.CDLL(lib_path)
    if arch == "x86_64":
        lib.LLVMInitializeX86TargetInfo()
        lib.LLVMInitializeX86TargetMC()
        lib.LLVMInitializeX86Disassembler()
        triple = b"x86_64-unknown-linux-gnu"
    else:
        lib.LLVMInitializeAArch64TargetInfo()
        lib.LLVMInitializeAArch64TargetMC()
        lib.LLVMInitializeAArch64Disassembler()
        triple = b"aarch64-unknown-linux-gnu"

    lib.LLVMCreateDisasm.argtypes = [
        ctypes.c_char_p,
        ctypes.c_void_p,
        ctypes.c_int,
        ctypes.c_void_p,
        ctypes.c_void_p,
    ]
    lib.LLVMCreateDisasm.restype = ctypes.c_void_p
    lib.LLVMSetDisasmOptions.argtypes = [ctypes.c_void_p, ctypes.c_uint64]
    lib.LLVMSetDisasmOptions.restype = ctypes.c_int
    lib.LLVMDisasmInstruction.argtypes = [
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_uint64,
        ctypes.c_uint64,
        ctypes.c_char_p,
        ctypes.c_size_t,
    ]
    lib.LLVMDisasmInstruction.restype = ctypes.c_size_t
    lib.LLVMDisasmDispose.argtypes = [ctypes.c_void_p]

    dc = lib.LLVMCreateDisasm(triple, None, 0, None, None)
    if not dc:
        raise RuntimeError(f"LLVMCreateDisasm failed for triple {triple.decode()}")

    try:
        if arch == "x86_64":
            # LLVMDisassembler_Option_AsmPrinterVariant = 4 (Intel syntax on x86_64).
            lib.LLVMSetDisasmOptions(dc, 4)

        out_buf = ctypes.create_string_buffer(256)
        funcs: list[FunctionMetrics] = []
        for sym_name, vaddr, file_off, sym_size in sym_entries:
            code = data[file_off : file_off + sym_size]
            cbuf = (ctypes.c_ubyte * sym_size).from_buffer_copy(code)
            base_ptr = ctypes.addressof(cbuf)
            insns: list[Instruction] = []
            off = 0
            while off < sym_size:
                n = lib.LLVMDisasmInstruction(
                    dc, base_ptr + off, sym_size - off, vaddr + off, out_buf, len(out_buf)
                )
                if n == 0:
                    off += 1
                    continue
                text = out_buf.value.decode("utf-8", errors="replace").strip()
                parts = text.split(None, 1)
                if parts:
                    insns.append(
                        Instruction(
                            addr=vaddr + off,
                            size=int(n),
                            mnemonic=parts[0],
                            operands=parts[1].strip() if len(parts) > 1 else "",
                        )
                    )
                off += int(n)
            funcs.append(analyze_instructions(sym_name, arch, insns, sym_size))
    finally:
        lib.LLVMDisasmDispose(dc)

    return BinaryReport(path=str(binary), arch=arch, backend=Path(lib_path).name, functions=funcs)


def inspect_binary(binary: Path, pattern: str, objdump_override: str | None = None) -> BinaryReport:
    if not binary.is_file():
        raise RuntimeError(f"Binary not found: {binary}")
    found = _find_objdump(objdump_override)
    if found is not None:
        tool, is_llvm = found
        report = _inspect_with_objdump(binary, pattern, tool, is_llvm)
    else:
        report = _inspect_with_libllvm(binary, pattern)

    if not report.functions:
        raise RuntimeError(
            f"No symbols matching {pattern!r} found in {binary}. "
            "Ensure the binary is unstripped (default for `zig build cli -Doptimize=ReleaseFast`)."
        )
    # Deterministic order: largest .text first, then symbol name.
    report.functions.sort(key=lambda f: (-f.text_bytes, f.symbol))
    return report


# ---------------------------------------------------------------------------
# Formatting & --compare regression checks
# ---------------------------------------------------------------------------


def _fmt_delta(delta: int, base: int) -> str:
    sign = "+" if delta > 0 else ""
    if base == 0:
        return f"{sign}{delta}"
    pct = 100.0 * delta / base
    return f"{sign}{delta} ({sign}{pct:.1f}%)"


def _pair_functions(
    base_funcs: list[FunctionMetrics], cand_funcs: list[FunctionMetrics]
) -> list[tuple[FunctionMetrics, FunctionMetrics]]:
    base_by_name = {f.symbol: f for f in base_funcs}
    cand_by_name = {f.symbol: f for f in cand_funcs}
    if set(base_by_name) == set(cand_by_name):
        return [(f, cand_by_name[f.symbol]) for f in base_funcs]
    # Zig suffixes comptime instantiations with __func_<N>, which can renumber between builds.
    # Pair by descending .text size rank when names shift.
    pairs: list[tuple[FunctionMetrics, FunctionMetrics]] = []
    for bf, cf in zip(base_funcs, cand_funcs):
        pairs.append((bf, cf))
    return pairs


def print_single_report(report: BinaryReport) -> None:
    print(f"Binary:  {report.path}")
    print(f"Arch:    {report.arch} (backend: {report.backend})")
    print()
    sym_w = max(len("Symbol"), max(len(f.symbol) for f in report.functions))
    header = (
        f"{'Symbol':{sym_w}}  {'.text (B)':>9}  {'Insns':>6}  "
        f"{'Frame (B)':>9}  {'Spills':>7}  {'Reloads':>7}  {'Stack Ops':>9}"
    )
    print(header)
    print("-" * len(header))
    for f in report.functions:
        print(
            f"{f.symbol:{sym_w}}  {f.text_bytes:9d}  {f.insns:6d}  "
            f"{f.frame_bytes:9d}  {f.spills:7d}  {f.reloads:7d}  {f.total_stack:9d}"
        )


def compare_reports(
    base: BinaryReport,
    cand: BinaryReport,
    max_frame_bytes: int,
    max_spill_pct: float,
    max_text_pct: float,
) -> tuple[list[dict], list[str]]:
    pairs = _pair_functions(base.functions, cand.functions)
    rows: list[dict] = []
    regressions: list[str] = []

    if len(base.functions) != len(cand.functions):
        regressions.append(
            f"instantiation count changed: base={len(base.functions)} cand={len(cand.functions)}"
        )

    for bf, cf in pairs:
        label = bf.symbol if bf.symbol == cf.symbol else f"{bf.symbol} -> {cf.symbol}"
        text_delta = cf.text_bytes - bf.text_bytes
        frame_delta = cf.frame_bytes - bf.frame_bytes
        spill_delta = cf.spills - bf.spills
        reload_delta = cf.reloads - bf.reloads
        stack_delta = cf.total_stack - bf.total_stack

        text_pct = (100.0 * text_delta / bf.text_bytes) if bf.text_bytes else 0.0
        stack_pct = (100.0 * stack_delta / bf.total_stack) if bf.total_stack else 0.0

        reasons: list[str] = []
        if frame_delta > max_frame_bytes:
            reasons.append(f"frame +{frame_delta}B (>{max_frame_bytes}B)")
        if stack_delta > 0 and stack_pct > max_spill_pct:
            reasons.append(f"stack ops +{stack_delta} (+{stack_pct:.1f}% > +{max_spill_pct:.1f}%)")
        if text_delta > 0 and text_pct > max_text_pct:
            reasons.append(f".text +{text_delta}B (+{text_pct:.1f}% > +{max_text_pct:.1f}%)")

        if reasons:
            regressions.append(f"{label}: {', '.join(reasons)}")

        rows.append(
            {
                "base_symbol": bf.symbol,
                "cand_symbol": cf.symbol,
                "label": label,
                "text_base": bf.text_bytes,
                "text_cand": cf.text_bytes,
                "text_delta": text_delta,
                "frame_base": bf.frame_bytes,
                "frame_cand": cf.frame_bytes,
                "frame_delta": frame_delta,
                "spills_base": bf.spills,
                "spills_cand": cf.spills,
                "spills_delta": spill_delta,
                "reloads_base": bf.reloads,
                "reloads_cand": cf.reloads,
                "reloads_delta": reload_delta,
                "stack_base": bf.total_stack,
                "stack_cand": cf.total_stack,
                "stack_delta": stack_delta,
                "status": "REGRESSION" if reasons else "OK",
                "reasons": reasons,
            }
        )

    return rows, regressions


def print_compare_report(base: BinaryReport, cand: BinaryReport, rows: list[dict], regressions: list[str]) -> None:
    print(f"BASE: {base.path} ({base.arch}, {base.backend})")
    print(f"CAND: {cand.path} ({cand.arch}, {cand.backend})")
    print()

    for r in rows:
        print(f"## {r['label']}  [{r['status']}]")
        metrics = [
            (".text (B)", r["text_base"], r["text_cand"], r["text_delta"]),
            ("Frame (B)", r["frame_base"], r["frame_cand"], r["frame_delta"]),
            ("Spills", r["spills_base"], r["spills_cand"], r["spills_delta"]),
            ("Reloads", r["reloads_base"], r["reloads_cand"], r["reloads_delta"]),
            ("Stack Ops", r["stack_base"], r["stack_cand"], r["stack_delta"]),
        ]
        print(f"  {'Metric':<11}  {'BASE':>9}  {'CAND':>9}  {'Delta':>18}")
        print(f"  {'-' * 11}  {'-' * 9}  {'-' * 9}  {'-' * 18}")
        for name, bval, cval, dval in metrics:
            print(f"  {name:<11}  {bval:9d}  {cval:9d}  {_fmt_delta(dval, bval):>18}")
        if r["reasons"]:
            print(f"  Flagged: {'; '.join(r['reasons'])}")
        print()

    if regressions:
        print("REGRESSION DETECTED:")
        for msg in regressions:
            print(f"  - {msg}")
    else:
        print("OK: no register-pressure or .text size regressions detected.")


def parse_args(argv: list[str] | None = None) -> argparse.Namespace:
    ap = argparse.ArgumentParser(
        description="Inspect Vm.runLoopInner .text size, stack frame, and spill/reload counts."
    )
    ap.add_argument(
        "binary",
        nargs="?",
        type=Path,
        default=None,
        help=f"Path to zqjs binary (default: {DEFAULT_BINARY.relative_to(ROOT)}).",
    )
    ap.add_argument(
        "--compare",
        nargs=2,
        metavar=("BASE", "CAND"),
        type=Path,
        default=None,
        help="Compare two binaries and flag register-pressure or .text size regressions.",
    )
    ap.add_argument(
        "--symbol",
        default=DEFAULT_SYMBOL,
        help=f"Symbol substring to inspect (default: {DEFAULT_SYMBOL!r}).",
    )
    ap.add_argument(
        "--objdump",
        default=None,
        help="Explicit path to llvm-objdump or objdump.",
    )
    ap.add_argument(
        "--max-frame-bytes",
        type=int,
        default=0,
        help="Max allowed prologue stack-frame growth in bytes before flagging (default: 0).",
    )
    ap.add_argument(
        "--max-spill-pct",
        type=float,
        default=5.0,
        help="Max allowed total stack spill+reload growth %% before flagging (default: 5.0).",
    )
    ap.add_argument(
        "--max-text-pct",
        type=float,
        default=5.0,
        help="Max allowed .text byte growth %% before flagging (default: 5.0).",
    )
    ap.add_argument(
        "--no-fail",
        action="store_true",
        help="Exit 0 even when --compare detects regressions.",
    )
    ap.add_argument(
        "--json",
        action="store_true",
        help="Emit JSON output.",
    )
    args = ap.parse_args(argv)
    if args.compare is not None and args.binary is not None:
        ap.error("Specify either a positional BINARY or --compare BASE CAND, not both.")
    return args


def main(argv: list[str] | None = None) -> int:
    args = parse_args(argv)
    try:
        if args.compare is not None:
            base_path, cand_path = args.compare
            base = inspect_binary(base_path, args.symbol, args.objdump)
            cand = inspect_binary(cand_path, args.symbol, args.objdump)
            rows, regressions = compare_reports(
                base, cand, args.max_frame_bytes, args.max_spill_pct, args.max_text_pct
            )
            if args.json:
                payload = {
                    "base": dataclasses.asdict(base),
                    "cand": dataclasses.asdict(cand),
                    "comparisons": rows,
                    "regressions": regressions,
                }
                print(json.dumps(payload, indent=2))
            else:
                print_compare_report(base, cand, rows, regressions)
            return 1 if (regressions and not args.no_fail) else 0

        target = args.binary if args.binary is not None else DEFAULT_BINARY
        report = inspect_binary(target, args.symbol, args.objdump)
        if args.json:
            payload = dataclasses.asdict(report)
            for f in payload["functions"]:
                f["total_stack"] = f["spills"] + f["reloads"]
            print(json.dumps(payload, indent=2))
        else:
            print_single_report(report)
        return 0
    except RuntimeError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())

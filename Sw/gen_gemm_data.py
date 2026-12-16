#!/usr/bin/env python3
"""Seeded GEMM data generator for LittleSOC.

One script produces every form of the matrix data, so measurements #1, #2 and #3
all solve the identical problem (design.md, methodology rule 2).

Outputs, relative to the LittleSOC repo root:
  Sw/gemm_data.h                  A_init and B_init for the C programs
  Src/InitMem/data_ch0..3.mem     GPU data memory, one 128-bit line per row, per channel
  Src/InitMem/expected_c.mem      reference C, row-major, one 32-bit word per line
With --kernel <assembled .mem from gpu_assembler>, also:
  Sw/gemm_kernel.h                const uint32_t gpu_kernel[] for gemm_host.c
  Src/InitMem/instr_ch0..3.mem    GPU instruction memory, one 32-bit word per row

GPU memory layout (matches LittleGPU tb_gpu.load_data_word and mem_controller):
  byte address = [ row | channel | byte-in-line ]
  data:  16-byte lines, 4 channels, 512 rows. channel = (addr / 16) % 4, row = (addr / 16) / 4
         word k of a line is at bits [32k +: 32], so byte b of a line is at bits [8b +: 8]
  instr: 4-byte words, 4 channels, 512 rows. channel = (addr / 4) % 4, row = (addr / 4) / 4
Buffers (design.md "GEMM buffer layout"): A at 0x0000, B at 0x1000, C at 0x2000, row-major int32.

The random source is SplitMix64, written out below, so the data does not depend on the
Python version and can be reproduced in any language.

Usage:
  python Sw/gen_gemm_data.py                      write the files
  python Sw/gen_gemm_data.py --check              fail if the files on disk differ
  python Sw/gen_gemm_data.py --kernel k.mem       also write the kernel files
  python Sw/gen_gemm_data.py --n 16               smaller fallback problem
"""
from __future__ import annotations

import argparse
import re
import struct
import sys
from pathlib import Path

LINE_BYTES = 16
NUM_DATA_CH = 4
NUM_INSTR_CH = 4
DEPTH = 512
DATA_BYTES = LINE_BYTES * NUM_DATA_CH * DEPTH
A_BASE, B_BASE, C_BASE = 0x0000, 0x1000, 0x2000
ELEM_MIN, ELEM_MAX = -128, 127
DEFAULT_SEED = 1
MAX_N = 32  # one n*n int32 matrix must fit in its 0x1000 byte slot
M64 = (1 << 64) - 1


class SplitMix64:
    def __init__(self, seed: int) -> None:
        self.s = seed & M64

    def next(self) -> int:
        self.s = (self.s + 0x9E3779B97F4A7C15) & M64
        z = self.s
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & M64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & M64
        return z ^ (z >> 31)


def wrap32(x: int) -> int:
    return ((x + (1 << 31)) & 0xFFFFFFFF) - (1 << 31)


def u32(x: int) -> int:
    return x & 0xFFFFFFFF


def gen_matrix(rng: SplitMix64, n: int) -> list[list[int]]:
    span = ELEM_MAX - ELEM_MIN + 1
    return [[(rng.next() % span) + ELEM_MIN for _ in range(n)] for _ in range(n)]


def matmul_ref(a, b, n):
    """Plain triple loop, the same formulation as gemm_cpu.c and the GPU kernel."""
    c = [[0] * n for _ in range(n)]
    for i in range(n):
        for j in range(n):
            acc = 0
            for k in range(n):
                acc = wrap32(acc + a[i][k] * b[k][j])
            c[i][j] = acc
    return c


def matmul_alt(a, b, n):
    """Independent formulation (row times transposed column) used only to cross-check."""
    bt = list(zip(*b))
    return [[wrap32(sum(x * y for x, y in zip(a[i], bt[j]))) for j in range(n)] for i in range(n)]


def build_image(a, b, n) -> bytearray:
    img = bytearray(DATA_BYTES)
    for base, m in ((A_BASE, a), (B_BASE, b)):
        for i in range(n):
            for j in range(n):
                struct.pack_into("<i", img, base + 4 * (i * n + j), m[i][j])
    return img  # C region stays zero, the kernel writes it


def data_channel_text(img: bytearray, ch: int) -> str:
    lines = []
    for row in range(DEPTH):
        idx = row * NUM_DATA_CH + ch
        line = bytes(img[idx * LINE_BYTES:(idx + 1) * LINE_BYTES])
        lines.append(line[::-1].hex())  # byte 15 first, so byte 0 lands at bits [7:0]
    return "\n".join(lines) + "\n"


def instr_channel_text(words: list[int], ch: int) -> str:
    lines = []
    for row in range(DEPTH):
        i = row * NUM_INSTR_CH + ch
        lines.append(f"{(words[i] if i < len(words) else 0):08x}")
    return "\n".join(lines) + "\n"


def load_kernel(path: Path) -> list[int]:
    words = []
    for ln, raw in enumerate(path.read_text().splitlines(), 1):
        s = raw.strip()
        if not s or s.startswith("//"):
            continue
        try:
            w = int(s, 16)
        except ValueError:
            raise SystemExit(f"{path}:{ln}: not a hex word: {s!r}")
        if not 0 <= w <= 0xFFFFFFFF:
            raise SystemExit(f"{path}:{ln}: word does not fit in 32 bits: {s!r}")
        words.append(w)
    if not words:
        raise SystemExit(f"{path}: no instruction words")
    if len(words) > NUM_INSTR_CH * DEPTH:
        raise SystemExit(f"{path}: {len(words)} words exceed instruction memory ({NUM_INSTR_CH * DEPTH})")
    return words


def c_array(name: str, ctype: str, values, per_line: int, fmt) -> str:
    rows = []
    for i in range(0, len(values), per_line):
        rows.append("    " + ", ".join(fmt(v) for v in values[i:i + per_line]) + ",")
    return f"static const {ctype} {name}[{len(values)}] = {{\n" + "\n".join(rows) + "\n};\n"


def header_text(a, b, n, seed) -> str:
    flat_a = [v for r in a for v in r]
    flat_b = [v for r in b for v in r]
    out = [
        "// generated by Sw/gen_gemm_data.py, do not edit",
        f"// seed={seed} n={n} element range [{ELEM_MIN}, {ELEM_MAX}]",
        "#ifndef GEMM_DATA_H",
        "#define GEMM_DATA_H",
        "#include <stdint.h>",
        "",
        f"#define GEMM_N {n}",
        f"#define GPU_A_OFFSET 0x{A_BASE:04x}",
        f"#define GPU_B_OFFSET 0x{B_BASE:04x}",
        f"#define GPU_C_OFFSET 0x{C_BASE:04x}",
        "",
        c_array("A_init", "int32_t", flat_a, n, lambda v: f"{v:4d}"),
        c_array("B_init", "int32_t", flat_b, n, lambda v: f"{v:4d}"),
        "#endif",
        "",
    ]
    return "\n".join(out)


def kernel_header_text(words: list[int], name: str) -> str:
    return "\n".join([
        f"// generated by Sw/gen_gemm_data.py from {name}, do not edit",
        "#ifndef GEMM_KERNEL_H",
        "#define GEMM_KERNEL_H",
        "#include <stdint.h>",
        "",
        f"#define GPU_KERNEL_WORDS {len(words)}",
        c_array("gpu_kernel", "uint32_t", words, 4, lambda v: f"0x{v:08x}"),
        "#endif",
        "",
    ])


def generate(n: int, seed: int, kernel: Path | None):
    if not 1 <= n <= MAX_N:
        raise SystemExit(f"--n must be in 1..{MAX_N} (one matrix must fit in its 0x1000 byte slot)")
    rng = SplitMix64(seed)
    a = gen_matrix(rng, n)
    b = gen_matrix(rng, n)
    c = matmul_ref(a, b, n)
    img = build_image(a, b, n)

    outs: dict[str, str] = {"Sw/gemm_data.h": header_text(a, b, n, seed)}
    for ch in range(NUM_DATA_CH):
        outs[f"Src/InitMem/data_ch{ch}.mem"] = data_channel_text(img, ch)
    outs["Src/InitMem/expected_c.mem"] = "\n".join(f"{u32(v):08x}" for r in c for v in r) + "\n"

    words = None
    if kernel is not None:
        words = load_kernel(kernel)
        outs["Sw/gemm_kernel.h"] = kernel_header_text(words, kernel.name)
        for ch in range(NUM_INSTR_CH):
            outs[f"Src/InitMem/instr_ch{ch}.mem"] = instr_channel_text(words, ch)
    return outs, a, b, c, img, words


def parse_c_ints(text: str, name: str) -> list[int]:
    m = re.search(rf"static const \w+ {name}\[\d+\]\s*=\s*\{{([^}}]*)\}}", text)
    if not m:
        raise AssertionError(f"array {name} not found in generated header")
    return [int(tok, 0) for tok in re.findall(r"-?\w+", m.group(1))]


def selfcheck(outs, a, b, n, img, words) -> None:
    """Read the generated text back through an independent path and compare."""
    errs: list[str] = []

    # data memory, read back the way tb_gpu.load_data_word addresses it
    chans = []
    for ch in range(NUM_DATA_CH):
        lines = outs[f"Src/InitMem/data_ch{ch}.mem"].split()
        if len(lines) != DEPTH or any(len(s) != LINE_BYTES * 2 for s in lines):
            errs.append(f"data_ch{ch}.mem: expected {DEPTH} lines of {LINE_BYTES * 2} hex digits")
            continue
        chans.append([int(s, 16) for s in lines])

    def read_word(byte_addr: int) -> int:
        word_idx = (byte_addr % LINE_BYTES) // 4
        ch = (byte_addr // LINE_BYTES) % NUM_DATA_CH
        row = (byte_addr // LINE_BYTES) // NUM_DATA_CH
        return (chans[ch][row] >> (32 * word_idx)) & 0xFFFFFFFF

    if len(chans) == NUM_DATA_CH:
        used = set()
        for base, m in ((A_BASE, a), (B_BASE, b)):
            for i in range(n):
                for j in range(n):
                    addr = base + 4 * (i * n + j)
                    used.add(addr)
                    if read_word(addr) != u32(m[i][j]):
                        errs.append(f"data word at 0x{addr:04x} does not match matrix element [{i}][{j}]")
        for addr in range(0, DATA_BYTES, 4):
            if addr not in used and read_word(addr) != 0:
                errs.append(f"data word at 0x{addr:04x} should be zero")
                break
        # byte-level reconstruction must equal the canonical flat image
        rebuilt = bytearray(DATA_BYTES)
        for ch in range(NUM_DATA_CH):
            for row in range(DEPTH):
                idx = row * NUM_DATA_CH + ch
                rebuilt[idx * LINE_BYTES:(idx + 1) * LINE_BYTES] = chans[ch][row].to_bytes(LINE_BYTES, "little")
        if rebuilt != img:
            errs.append("byte-level reconstruction of data memory differs from the flat image")

    # headers
    hdr = outs["Sw/gemm_data.h"]
    if parse_c_ints(hdr, "A_init") != [v for r in a for v in r]:
        errs.append("gemm_data.h A_init does not match A")
    if parse_c_ints(hdr, "B_init") != [v for r in b for v in r]:
        errs.append("gemm_data.h B_init does not match B")

    # expected C against the independent formulation
    alt = matmul_alt(a, b, n)
    got = [wrap32(int(s, 16)) for s in outs["Src/InitMem/expected_c.mem"].split()]
    if got != [v for r in alt for v in r]:
        errs.append("expected_c.mem does not match the independent matmul")

    # kernel
    if words is not None:
        ichans = [[int(s, 16) for s in outs[f"Src/InitMem/instr_ch{ch}.mem"].split()] for ch in range(NUM_INSTR_CH)]
        if any(len(c) != DEPTH for c in ichans):
            errs.append("instr_ch*.mem: wrong number of rows")
        else:
            for i in range(NUM_INSTR_CH * DEPTH):
                want = words[i] if i < len(words) else 0
                if ichans[i % NUM_INSTR_CH][i // NUM_INSTR_CH] != want:
                    errs.append(f"instruction word {i} is in the wrong channel or row")
                    break
        if parse_c_ints(outs["Sw/gemm_kernel.h"], "gpu_kernel") != words:
            errs.append("gemm_kernel.h gpu_kernel does not match the kernel")

    if errs:
        raise SystemExit("self-check FAILED:\n  " + "\n  ".join(errs))


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--n", type=int, default=32, help="matrix dimension, 1..32 (default 32)")
    ap.add_argument("--seed", type=lambda s: int(s, 0), default=DEFAULT_SEED, help=f"default {DEFAULT_SEED}")
    ap.add_argument("--kernel", type=Path, help="assembled kernel .mem from gpu_assembler")
    ap.add_argument("--root", type=Path, default=Path(__file__).resolve().parent.parent,
                    help="LittleSOC repo root (default: parent of Sw/)")
    ap.add_argument("--check", action="store_true", help="compare with files on disk, write nothing")
    args = ap.parse_args()

    outs, a, b, c, img, words = generate(args.n, args.seed, args.kernel)
    selfcheck(outs, a, b, args.n, img, words)

    if args.check:
        bad = []
        for rel, text in outs.items():
            p = args.root / rel
            if not p.exists():
                bad.append(f"missing  {rel}")
            elif p.read_text() != text:
                bad.append(f"differs  {rel}")
        if bad:
            print("generated files are out of date:\n  " + "\n  ".join(bad))
            return 1
        print(f"OK: {len(outs)} files match (n={args.n}, seed={args.seed})")
        return 0

    for rel, text in outs.items():
        p = args.root / rel
        p.parent.mkdir(parents=True, exist_ok=True)
        with open(p, "w", newline="\n") as f:
            f.write(text)
    print(f"wrote {len(outs)} files under {args.root} (n={args.n}, seed={args.seed}, self-check passed)")
    print(f"C[0][0]={c[0][0]}  C[{args.n - 1}][{args.n - 1}]={c[-1][-1]}  sum(C)={sum(map(sum, c))}")
    return 0


if __name__ == "__main__":
    sys.exit(main())

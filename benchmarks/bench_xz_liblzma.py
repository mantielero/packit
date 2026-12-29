#!/usr/bin/env python3
"""liblzma reference for benchmarks/bench_xz_compare.nim (X0).

Measures the same fixed real-corpus files and levels (1, 6, 9) as the packit
benchmark, emitting the same CSV schema. Each (operation, file, level) runs
in a fresh Python process so peak memory is measured from inside that process
via /proc/self/status VmHWM and the data-only baseline can be subtracted.

Usage:
  python3 benchmarks/bench_xz_liblzma.py --out:liblzma_xz.csv
  python3 benchmarks/bench_xz_liblzma.py --corpus:benchmarks/corpus --out:...
"""

import argparse
import lzma
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import time

DEFAULT_FILES = ["binary.bin", "data.csv", "data.json", "sources.tar",
                 "text.nim.md"]
HEADER = ("impl,op,level,file,ms,size,vmhwm_kb,baseline_kb,"
          "mem_delta_kb,checked")


def read_vmhwm_kb():
    try:
        with open("/proc/self/status", "r", encoding="ascii") as f:
            for line in f:
                if line.startswith("VmHWM:"):
                    return int(line.split()[1])
    except OSError:
        pass
    return 0


def format_row(op, level, name, ms, size, vmhwm, baseline, checked):
    delta = max(0, vmhwm - baseline)
    return (f"liblzma,{op},{level},{name},{ms:.4f},{size},"
            f"{vmhwm},{baseline},{delta},{1 if checked else 0}")


def compress_opts(level):
    return dict(format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64, preset=level)


def run_child(args):
    mode = args.child
    path = args.file
    name = os.path.basename(path)
    level = args.level
    baseline = args.baseline

    if mode == "base_comp":
        data = open(path, "rb").read()
        vmhwm = read_vmhwm_kb()
        return format_row("base_comp", level, name, 0.0, len(data),
                          vmhwm, vmhwm, True)

    if mode == "base_decomp":
        data = open(path, "rb").read()
        compressed = open(args.xz, "rb").read()
        out = bytearray(len(data))
        # Touch the preallocated output so the baseline covers the data
        # buffers (original, compressed and decoded) but no codec state.
        if out:
            out[0] = 0
            out[-1] = 0
        vmhwm = read_vmhwm_kb()
        return format_row("base_decomp", level, name, 0.0, len(compressed),
                          vmhwm, vmhwm, True)

    data = open(path, "rb").read()

    if mode == "comp":
        opts = compress_opts(level)
        last = lzma.compress(data, **opts)
        del last
        samples = []
        for _ in range(args.runs):
            last = None
            t0 = time.perf_counter()
            last = lzma.compress(data, **opts)
            samples.append((time.perf_counter() - t0) * 1000.0)
        vmhwm = read_vmhwm_kb()
        # Verify after recording VmHWM so decompression memory does not
        # contaminate the compression figure.
        checked = lzma.decompress(last) == data
        if args.xz:
            os.makedirs(os.path.dirname(os.path.abspath(args.xz)),
                        exist_ok=True)
            with open(args.xz, "wb") as f:
                f.write(last)
        ms = statistics.median(samples)
        return format_row("comp", level, name, ms, len(last), vmhwm,
                          baseline, checked)

    if mode == "decomp":
        compressed = open(args.xz, "rb").read()
        last = lzma.decompress(compressed)
        del last
        samples = []
        for _ in range(args.runs):
            last = None
            t0 = time.perf_counter()
            last = lzma.decompress(compressed)
            samples.append((time.perf_counter() - t0) * 1000.0)
        vmhwm = read_vmhwm_kb()
        checked = last == data
        ms = statistics.median(samples)
        return format_row("decomp", level, name, ms, len(compressed), vmhwm,
                          baseline, checked)

    raise SystemExit(f"unknown child mode: {mode}")


def invoke_child(argv):
    proc = subprocess.run(argv, capture_output=True, text=True)
    if proc.returncode != 0:
        raise SystemExit("reference child failed: " + proc.stdout + proc.stderr)
    lines = [ln for ln in proc.stdout.splitlines() if ln.strip()]
    if not lines:
        raise SystemExit("reference child produced no CSV row")
    return lines[-1]


def parse_regions(argv):
    """Let the self-invocation use the same --key:value syntax as Nim."""
    out = []
    for a in argv:
        if a.startswith("--") and ":" in a:
            k, v = a[2:].split(":", 1)
            out.extend([f"--{k}", v])
        else:
            out.append(a)
    return out


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--corpus", default="benchmarks/corpus")
    parser.add_argument("--out", default="")
    parser.add_argument("--files", default=",".join(DEFAULT_FILES))
    parser.add_argument("--levels", default="1,6,9")
    parser.add_argument("--runs-comp", type=int, default=3)
    parser.add_argument("--runs-decomp", type=int, default=5)
    parser.add_argument("--child", choices=["comp", "decomp", "base_comp",
                                           "base_decomp"])
    parser.add_argument("--file", default="")
    parser.add_argument("--level", type=int, default=0)
    parser.add_argument("--xz", default="")
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--baseline", type=int, default=0)
    args = parser.parse_args(parse_regions(sys.argv[1:]))

    if args.child:
        sys.stdout.write(run_child(args) + "\n")
        return

    corpus = os.path.abspath(args.corpus)
    files = [x for x in args.files.split(",") if x]
    levels = [int(x) for x in args.levels.split(",") if x]
    for name in files:
        if not os.path.isfile(os.path.join(corpus, name)):
            raise SystemExit("corpus file missing: " + name)

    tmp = tempfile.mkdtemp(prefix="packit_xz_liblzma_")
    rows = [HEADER]
    try:
        for name in files:
            path = os.path.join(corpus, name)
            base_comp = int(invoke_child([
                sys.executable, os.path.abspath(__file__),
                f"--child:base_comp", f"--file:{path}"]).split(",")[6])
            for level in levels:
                xzpath = os.path.join(tmp, f"{name}.L{level}.xz")
                comp_row = invoke_child([
                    sys.executable, os.path.abspath(__file__),
                    "--child:comp", f"--file:{path}", f"--level:{level}",
                    f"--runs:{args.runs_comp}", f"--xz:{xzpath}",
                    f"--baseline:{base_comp}"])
                rows.append(comp_row)

                base_dec = int(invoke_child([
                    sys.executable, os.path.abspath(__file__),
                    "--child:base_decomp", f"--file:{path}",
                    f"--level:{level}", f"--xz:{xzpath}"]).split(",")[6])
                dec_row = invoke_child([
                    sys.executable, os.path.abspath(__file__),
                    "--child:decomp", f"--file:{path}", f"--level:{level}",
                    f"--runs:{args.runs_decomp}", f"--xz:{xzpath}",
                    f"--baseline:{base_dec}"])
                rows.append(dec_row)
    finally:
        shutil.rmtree(tmp, ignore_errors=True)

    text = "\n".join(rows) + "\n"
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(text)
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()

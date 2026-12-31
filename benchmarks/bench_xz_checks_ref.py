#!/usr/bin/env python3
"""liblzma/hashlib reference for benchmarks/bench_xz_checks.nim (X4).

Measures liblzma's lzma_crc64 (via ctypes) and hashlib SHA-256 on the same
real-corpus files and with the same per-file iteration counts as the Nim
benchmark. Emits the CSV schema consumed by bench_xz_checks.nim.
"""

import argparse
import ctypes
import ctypes.util
import hashlib
import os
import statistics
import sys
import time

DEFAULT_FILES = ["binary.bin", "data.csv", "data.json", "sources.tar",
                 "text.nim.md"]
HEADER = "impl,op,file,bytes,iters,ms,mbps,value,checked"
CRC64_TARGET_BYTES = 64 * 1024 * 1024
SHA256_TARGET_BYTES = 16 * 1024 * 1024


def parse_regions(argv):
    out = []
    for a in argv:
        if a.startswith("--") and ":" in a:
            k, v = a[2:].split(":", 1)
            out.extend([f"--{k}", v])
        else:
            out.append(a)
    return out


def iterations_for(op, n):
    target = CRC64_TARGET_BYTES if op == "crc64" else SHA256_TARGET_BYTES
    return max(1, (target + max(1, n) - 1) // max(1, n))


def load_liblzma_crc64():
    name = ctypes.util.find_library("lzma")
    if not name:
        raise SystemExit("liblzma not found (needed for lzma_crc64 reference)")
    lib = ctypes.CDLL(name)
    if not hasattr(lib, "lzma_crc64"):
        raise SystemExit("liblzma has no lzma_crc64 symbol")
    fn = lib.lzma_crc64
    fn.argtypes = [ctypes.c_void_p, ctypes.c_size_t, ctypes.c_uint64]
    fn.restype = ctypes.c_uint64
    # Keep the shared library alive.
    fn._packit_lib = lib
    return fn


def row(op, name, n, iters, ms, value):
    mbps = (n * iters) / (ms / 1000.0) / 1.0e6 if ms > 0 else 0.0
    return (f"reference,{op},{name},{n},{iters},{ms:.4f},"
            f"{mbps:.2f},{value},1")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--corpus", default="benchmarks/corpus")
    parser.add_argument("--files", default=",".join(DEFAULT_FILES))
    parser.add_argument("--runs", type=int, default=9)
    parser.add_argument("--out", default="")
    args = parser.parse_args(parse_regions(sys.argv[1:]))

    corpus = os.path.abspath(args.corpus)
    files = [x for x in args.files.split(",") if x]
    for name in files:
        if not os.path.isfile(os.path.join(corpus, name)):
            raise SystemExit("corpus file missing: " + name)

    crc64_fn = load_liblzma_crc64()
    lines = [HEADER]
    for name in files:
        data = open(os.path.join(corpus, name), "rb").read()
        n = len(data)

        crc_iters = iterations_for("crc64", n)
        buf = ctypes.create_string_buffer(data)
        ptr = ctypes.cast(buf, ctypes.c_void_p)
        for _ in range(2):
            value = crc64_fn(ptr, n, 0)
        samples = []
        for _ in range(max(1, args.runs)):
            t0 = time.perf_counter()
            for _ in range(crc_iters):
                value = crc64_fn(ptr, n, 0)
            samples.append((time.perf_counter() - t0) * 1000.0)
        lines.append(row("crc64", name, n, crc_iters,
                         statistics.median(samples), f"{value:016x}"))

        sha_iters = iterations_for("sha256", n)
        for _ in range(2):
            digest = hashlib.sha256(data).digest()
        samples = []
        for _ in range(max(1, args.runs)):
            t0 = time.perf_counter()
            for _ in range(sha_iters):
                digest = hashlib.sha256(data).digest()
            samples.append((time.perf_counter() - t0) * 1000.0)
        lines.append(row("sha256", name, n, sha_iters,
                         statistics.median(samples), digest.hex()))

    text = "\n".join(lines) + "\n"
    if args.out:
        with open(args.out, "w", encoding="utf-8") as f:
            f.write(text)
    else:
        sys.stdout.write(text)


if __name__ == "__main__":
    main()

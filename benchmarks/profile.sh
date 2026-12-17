#!/usr/bin/env bash
# Profiling helper (plan v3, Task 0). Not committed as CI output.
# Requires valgrind/callgrind. Usage:
#   bash benchmarks/profile.sh [program.nim] [extra nim args...]
# Example:
#   bash benchmarks/profile.sh benchmarks/bench_inflate_direct.nim
set -euo pipefail
prog="${1:-benchmarks/bench_inflate_direct.nim}"
shift || true
out="/tmp/packit_profile_$(basename "${prog%.nim}")"
nim c -d:release --mm:orc --debugger:native --passC:-fno-inline-functions \
  --path:src --passL:-ldeflate -o:"$out" "$@" "$prog"
valgrind --tool=callgrind --branch-sim=yes --cache-sim=yes \
  --callgrind-out-file="${out}.callgrind" "$out"
callgrind_annotate --show=Ir,Bcm,D1mr "${out}.callgrind" | head -60
echo "callgrind output: ${out}.callgrind"

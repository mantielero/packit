# Package

version       = "0.1.0"
author        = "Nim Community"
description   = "Archive containers and compression codecs for Nim (ZIP MVP: store/deflate)"
license       = "MIT"
srcDir        = "src"

# Dependencies

requires "nim >= 2.0.0"

# Tasks

task test, "Run test suite":
  withDir thisDir():
    for t in [
      "tests/test_zip_roundtrip.nim",
      "tests/test_zip_edge_cases.nim",
      "tests/test_limits.nim",
      "tests/test_zip2_fixtures.nim"
    ]:
      exec "nim c -r --mm:orc --path:src " & t

task bench, "Run basic ZIP benchmarks (release)":
  withDir thisDir():
    exec "nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim"

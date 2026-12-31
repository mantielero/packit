# Package

version       = "0.1.0"
author        = "Nim Community"
description   = "Archive containers and compression codecs for Nim (ZIP MVP: store/deflate)"
license       = "MIT"
srcDir        = "src"

# Dependencies

requires "nim >= 2.0.0"
requires "nimcrypto >= 0.7.3"

# Tasks

task test, "Run test suite (ORC)":
  withDir thisDir():
    for t in [
      "tests/test_zip_roundtrip.nim",
      "tests/test_zip_edge_cases.nim",
      "tests/test_limits.nim",
      "tests/test_zip2_fixtures.nim",
      "tests/test_single_stream.nim",
      "tests/test_xz_checks.nim",
      "tests/test_xz_checks_hw.nim",
      "tests/test_xz_format.nim",
      "tests/test_xz_filters.nim",
      "tests/test_xz_decoder.nim",
      "tests/test_xz_encoder.nim",
      "tests/test_xz_parallel.nim",
      "tests/test_xz_index.nim",
      "tests/test_xz_robustness.nim",
      "tests/test_lzma.nim",
      "tests/test_tar.nim",
      "tests/test_metadata.nim",
      "tests/test_cp437.nim",
      "tests/test_edge_cases.nim",
      "tests/test_phase1_regressions.nim",
      "tests/test_fuzz_smoke.nim",
      "tests/test_zstd.nim",
      "tests/test_zstd_dec.nim",
      "tests/test_zstd_enc.nim",
      "tests/test_zstd_stream.nim",
      "tests/test_encryption.nim",
      "tests/test_libdeflate.nim",
      "tests/test_inflate_fast.nim",
      "tests/test_inflate_fast2.nim",
      "tests/test_inflate_incremental.nim",
      "tests/test_deflate_dyn.nim",
      "tests/test_deflate_encoder_diff.nim",
      "tests/test_limited_lengths_property.nim",
      "tests/test_crc32_fast.nim",
      "tests/test_parallel.nim"
    ]:
      exec "nim c -r --mm:orc --path:src " & t

task benchCodec, "Run reproducible codec baseline benchmark (release, median CSV)":
  withDir thisDir():
    exec "nim c -r -d:release --mm:orc --path:src benchmarks/bench_codec_baseline.nim"

task bench, "Run reproducible ZIP baseline benchmark (release, median CSV)":
  withDir thisDir():
    exec "nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim"


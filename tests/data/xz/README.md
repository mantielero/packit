# XZ / LZMA2 fixtures

All fixtures in this directory were generated with XZ Utils 5.8.5 unless noted
otherwise. `sample.bin` and `filters_input.bin` are the shared uncompressed
inputs.

- `sample_{none,crc32,crc64,sha256}.xz`: one block per check type.
- `sample_multi_block.xz`: multi-block stream.
- `sample_lzma2.raw` / `sample_lzma2_level0.raw`: raw LZMA2 payloads.
- `filters_*.xz`: one fixture per Delta/BCJ filter, start offset and chain,
  using `filters_input.bin`; for example
  `xz --riscv=start=12 --lzma2=preset=6,dict=8MiB -c filters_input.bin`.
- `filters_riscv_sha256_start.xz`: recent XZ Utils (minimum reader 5.6.0)
  multi-block RISC-V stream with a start offset and SHA-256 check:
  `xz --check=sha256 --block-size=8192 --riscv=start=12 --lzma2=preset=6,dict=8MiB -c filters_input.bin`.
- `filters_riscv_delta_start.xz`: RISC-V start offset + Delta chain with CRC32:
  `xz --check=crc32 --riscv=start=4 --delta=dist=8 --lzma2=preset=1,dict=1MiB -c filters_input.bin`.
- `unsupported_check_id2.xz`: valid zero-block framing with unsupported Check
  ID 2 (synthesized with XZ format CRC32/varint rules); decoders must report
  an unsupported check instead of crashing.
- `unsupported_filter_id.xz`: one-block stream whose block header uses unknown
  filter ID `0x0C` before LZMA2 (synthesized); decoders must report an
  unsupported filter.

`tests/test_xz_decoder.nim` verifies every supported fixture against the
stored payload; `tests/test_xz_index.nim` checks metadata validation and
`tests/test_xz_robustness.nim` cross-checks our encoder/decoder with the `xz`
CLI, runs deterministic mutation/truncation differential fuzzing and covers
the unsupported-feature fixtures.

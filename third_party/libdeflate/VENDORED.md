# Vendored libdeflate

- Version: **1.26** (`LIBDEFLATE_VERSION_STRING "1.26"`)
- Upstream: https://github.com/ebiggers/libdeflate
- Tarball: `libdeflate-1.26.tar.gz`
- SHA256 (tarball): `125856d4656e0feab660f94842f835923410c9281fedbcee64598c918da42b5a`
- Licence: MIT (see `COPYING` in this directory)

Contents: `libdeflate.h`, `common_defs.h`, `COPYING`, and `lib/`
compiled statically via `{.compile.}` in
`src/packit/codecs/libdeflate_deflate.nim` (default backend) and
`src/packit/io.nim` (CRC32 fast path; `crc32.c` + `cpu_features.c`
live there to avoid duplicate symbols).

To update: download the new release tarball, verify the SHA256
against the upstream release page, replace `lib/`, `libdeflate.h`
and `common_defs.h`, bump the version above, and re-run
`nimble test` plus `benchmarks/bench_baseline.nim`.

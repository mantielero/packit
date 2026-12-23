# LZMA_Alone (`.lzma`) fixtures

These fixtures were generated with XZ Utils 5.8.5 from `sample.bin`
(copied from `tests/data/xz/sample.bin`):

- `sample_unknown.lzma`: `xz --format=lzma -c sample.bin`
  (default properties, unknown size with end marker)
- `sample_lc4.lzma`: `xz --format=lzma --lzma1=lc=4,lp=0,pb=0 -c sample.bin`
- `sample_dict64k.lzma`: `xz --format=lzma --lzma1=dict=64KiB -c sample.bin`

`tests/test_lzma.nim` decodes all fixtures and also runs optional `xz`
interoperability checks in both directions when `xz` is available.

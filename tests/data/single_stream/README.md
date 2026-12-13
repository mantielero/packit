# Single-stream fixtures

Generated locally with Python 3 (`gzip`/`zlib` modules) from `hello.txt`:

- `hello.txt.gz`: gzip level 9 with FNAME flag (`gzip.GzipFile`).
- `hello.txt.zlib`: `zlib.compress(payload, 9)`.
- `flags.gz`: raw deflate stream wrapped in a gzip header with FEXTRA,
  FNAME and FCOMMENT flags set.

`hello.txt` is the expected decompressed payload for all three.

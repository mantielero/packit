# TAR fixtures

Generated locally with Python 3 `tarfile` from deterministic inputs
(`mtime=1600000000`, zero uid/gid):

- `python_ustar.tar`: USTAR archive with `hello.txt`, `sub/`, `sub/data.bin`.
- `python_longname.tar`: GNU format with a 142-byte path (GNU `L` header).
- `python_pax.tar`: PAX format with the same long path (pax `x` header).
- `python_ustar.tar.gz`: gzip-wrapped copy of `python_ustar.tar`.

Long-name payload is `long name payload`.

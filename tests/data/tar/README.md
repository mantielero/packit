# TAR fixtures

Generated locally with Python 3 `tarfile` from deterministic inputs
(`mtime=1600000000`, zero uid/gid):

- `python_ustar.tar`: USTAR archive with `hello.txt`, `sub/`, `sub/data.bin`.
- `python_longname.tar`: GNU format with a 142-byte path (GNU `L` header).
- `python_pax.tar`: PAX format with the same long path (pax `x` header).
- `python_ustar.tar.gz`: gzip-wrapped copy of `python_ustar.tar`.
- `gnu_sparse.tar`: GNU tar `--sparse` archive of a 100007-byte file
  with a zero hole and trailing `ENDDATA` (typeflag `S`).

Long-name payload is `long name payload`.

Additional symlink/permission fixtures (`python_meta.tar`,
`python_escape.tar`) are generated with Python `tarfile` (`mtime=1600000000`):
regular files at modes 0640/0755, a symlink to `target.txt`, and a symlink
whose target `../escape.txt` escapes the extraction directory.

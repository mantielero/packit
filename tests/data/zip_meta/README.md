# ZIP metadata fixtures

Generated locally with Python 3 `zipfile` (`create_system=3`, Unix external
attributes):

- `python_meta.zip`: `target.txt` (mode 0640), `script.sh` (mode 0755), and
  `link.txt` (symlink to `target.txt`).
- `python_escape.zip`: `escape.txt`, a symlink whose target `../escape.txt`
  escapes the extraction directory.

Used to test permission restoration and symlink extraction policies.

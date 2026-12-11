# Test data

This directory holds test fixtures used by the `packit` test suite.

The layout is organized by **container/format family** first, then by **upstream source**, so new container types and algorithms can be added without mixing fixtures:

```text
tests/data/
└── containers/
    └── zip/
        └── zip2/          # ZIP fixtures imported from zip-rs/zip2
            ├── legacy/    # legacy ZIP method fixtures (shrink/reduce/implode)
            └── folder/    # sample folder/archive support files
```

## Attribution / provenance

### `containers/zip/zip2/`

Files in this directory were copied from the `zip-rs/zip2` project test data:

- Source repository: <https://github.com/zip-rs/zip2>
- Source path: `tests/data/` (including `legacy/` and `folder/`)
- Upstream project: `zip` / `zip2` (Rust) by the zip-rs maintainers

The upstream `tests/data/README.md` and accompanying `LICENSE.*.txt` files are preserved alongside the fixtures.

Some fixtures inside that set originate from other upstreams (as documented by zip-rs/zip2), including:

- `deflate64.zip` from [dotnet/runtime-assets](https://github.com/dotnet/runtime-assets)
- `folder/binary.wmv` from [dotnet/runtime-assets](https://github.com/dotnet/runtime-assets)

See the preserved license/readme files in `containers/zip/zip2/` for details.

These fixtures are used here for interoperability/regression testing of ZIP parsing and extraction behavior.

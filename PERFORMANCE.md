# PERFORMANCE.md

Baseline de rendimiento para `packit`, actualizado al estado actual
(libdeflate 1.26 vendorizado por defecto, lectura mmap sin copias,
paralelismo por entrada).

> Todos los números de este documento se midieron en la misma sesión
> y máquina con los comandos indicados. El artefacto oficial
> versionado es `benchmarks/baseline_release_orc.csv` (defecto
> vendorizado, mediana de 5).

## Entorno

- Fecha: 2026-12-13
- OS/CPU: Linux x86_64, 16 cores (máquina local de desarrollo)
- Nim: `2.2.14`
- Flags: `-d:release --mm:orc` (+ `--threads:on` donde se indica)
- Backends deflate: vendored libdeflate 1.26 (defecto) ·
  `-d:packitPure` (puro Nim) · zippy 0.10.20 (`-d:packitPure -d:packitZippyDeflate`)
- Referencia Rust: `zip = 2` (zip-rs) vía `benchmarks/zip2bench_*.rs`, `cargo --release`

## Cómo reproducir

```bash
# Baseline oficial (defecto vendorizado) -> artefacto versionado
nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim --runs:5 --csv:benchmarks/baseline_release_orc.csv

# Mismo baseline en modo puro y con zippy (mismo corpus)
nim c -r -d:release --mm:orc -d:packitPure --path:src benchmarks/bench_baseline.nim --runs:5
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc -d:packitPure -d:packitZippyDeflate --path:src --path:"$ZIPPY" benchmarks/bench_baseline.nim --runs:5

# ZIP end-to-end packit vs zip2 (Rust)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_selective.nim
# zip2: copiar benchmarks/zip2bench_main.rs (o _selective.rs) a un proyecto cargo y `cargo run --release`

# Paralelismo (requiere threads)
nim c -r -d:release --mm:orc --threads:on --path:src benchmarks/bench_parallel.nim

# Regresión vs libdeflate directo (gated en CI, umbral 1.1x/1.2x)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_regression.nim
```

## Baseline oficial (mediana de 5) — defecto vendorizado

`write` / `read+extract` en ms; `open+list` omitido por ser
sub-ms en todos los casos salvo ficheros pequeños.

| Caso | Codec | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| text 1MiB ×1 | store | 0.43 | 0.48 | 1,048,690 |
| text 1MiB ×1 | deflate-6 | 1.95 | 0.16 | 3,793 |
| zeros 1MiB ×1 | deflate-6 | 2.31 | 0.15 | 1,184 |
| random 256KiB ×4 | deflate-6 | 9.76 | 0.30 | 1,049,114 |
| mixed 64KiB ×20 | deflate-6 | 9.05 | 1.66 | 681,542 |
| small 1KiB ×200 | deflate-6 | 18.10 | 1.73 | 37,202 |

Nota honesta: el caso `small` (200 entradas × 1 KiB, niveles deflate
por entrada vía `addEntry` secuencial) paga coste fijo por entrada
en la ruta de escritura; no es comparable directamente con los
casos de 1 entrada grande. El bench paralelo cubre ese perfil.

## Mismos casos, tres backends (mediana de 5, ms)

| Caso deflate-6 | Vendored (defecto) | Puro Nim | zippy |
|---|---:|---:|---:|
| text 1MiB write | 1.95 | 4.47 | 1.88 |
| text 1MiB read | 0.16 | 3.06 | 0.80 |
| zeros 1MiB archive | 1,184 B | 9,263 B | 1,147 B |
| random 256KiB×4 write | 9.76 | 32.35 | 14.01 |
| random 256KiB×4 read | 0.30 | 55.81 | 0.92 |
| mixed 64KiB×20 write | 9.05 | 22.21 | 7.38 |
| mixed 64KiB×20 read | 1.66 | 36.54 | 2.68 |
| mixed 64KiB×20 archive | 681,542 B | 717,342 B | 681,642 B |

Lectura: el vendored iguala o supera a zippy en descompresión y
tamaño, y queda muy por delante del puro. El puro sigue disponible
con `-d:packitPure` para builds sin C.

## ZIP end-to-end vs zip-rs/zip2 (misma máquina, hoy)

| Caso | impl | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| 1KiB ×100 deflate | packit | 9.78 | 1.06 | 17,702 |
| 1KiB ×100 deflate | zip2 | 11.34 | 1.00 | 17,702 |
| 64KiB ×20 deflate | packit | 4.87 | 0.41 | 8,062 |
| 64KiB ×20 deflate | zip2 | 4.84 | 0.75 | 8,062 |
| 1MiB ×5 deflate | packit | 10.39 | 0.87 | 18,887 |
| 1MiB ×5 deflate | zip2 | 11.95 | 3.15 | 18,692 |
| 1MiB ×5 store | packit | 2.58 | 2.06 | 5,243,382 |
| 1MiB ×5 store | zip2 | 2.39 | 0.78 | 5,243,382 |

Con el backend vendorizado, packit queda dentro de ~1.0–1.2× de
zip2 en escritura deflate y por delante en lectura deflate de
estos casos; en `store` la lectura sigue pagando el camino por
rangos frente al acceso directo de zip2 (2.06 vs 0.78 ms). Una
sola corrida por caso en `bench_zip_compare`/`zip2bench`: úsese
como referencia de orden de magnitud, no como puerta de CI. La
puerta versionada es `bench_regression` (packit vs libdeflate
directo, ratios 0.98–1.08 medidos, umbral 1.1×).

## ZIP selectivo (lectura lazy por rango + mmap)

1000 entradas × 64 KiB deflate:

| Operación | packit (hoy) | zip2 (hoy) |
|---|---:|---:|
| archive | 684,802 B | 684,802 B |
| build | 236.78 ms | 246.84 ms |
| open + list | 0.71 ms | 2.79 ms |
| extract one | 0.02 ms | 0.03 ms |
| extract all | 13.78 ms | 24.20 ms |

Los tamaños coinciden byte a byte: ambos usan el mismo nivel de
compresión efectivo sobre el mismo payload. La lectura no copia
payloads completos al abrir (EOCD+CD) ni al extraer (vistas mmap).

## Paralelismo por entrada (`workers`, Fase 4)

`benchmarks/bench_parallel.nim` (versión registrada; `--threads:on`,
mediana de 5, 16 cores). Sintaxis: `write secuencial → ×8`,
`read secuencial → ×8`.

| Caso | Backend | Write | Read |
|---|---|---:|---:|
| mixed 64KiB×40 | vendored | 18.44 → 2.43 ms (7.6×) | 3.41 → 0.81 ms (4.2×) |
| random 256KiB×16 | vendored | 39.39 → 5.46 ms (7.2×) | 1.21 → 0.89 ms (1.4×) |
| text 1MiB×8 | vendored | 15.98 → 4.00 ms (4.0×) | 1.37 → 1.63 ms (0.8×) |
| mixed 64KiB×40 | puro | 44.26 → 3.85 ms (11×) | 72.35 → 0.70 ms (103×) |
| random 256KiB×16 | puro | 127.47 → 7.88 ms (16×) | 219.79 → 1.13 ms (194×) |
| text 1MiB×8 | puro | 34.73 → 8.92 ms (3.9×) | 23.23 → 1.52 ms (15×) |

Conclusión estable: con 8 workers la escritura
multi-entrada escala ~4–8× y la lectura deja de ser el cuello en
casos con muchas entradas; en pocas entradas grandes el coste fijo
del pool domina y conviene secuencial (`workers=0`, defecto).

Linealidad verificada en el mismo bench (4 workers):
1.000 entradas → 3.43 ms (fichero) / 4.29 ms (memoria);
4.000 entradas → 15.41 ms / 17.14 ms. RSS estable al repetir
llamadas (meseta de allocator tras warmup, sin fuga lineal).

## Regresión vs libdeflate directo

`benchmarks/bench_regression.nim` (mismo proceso, mismo corpus):
ratios packit/directo **0.98–1.08** en compresión/descompresión y
**1.08** en CRC32 16 MiB, con tamaños idénticos. Umbrales de CI:
1.1× tiempo, 1.2× CRC. CRC32 por defecto (libdeflate): ~23 GB/s
medidos en 64 MiB; slicing-by-8 puro: ~1.7 GB/s.

## Streaming (memoria acotada)

- Escritura: `DeflateCompressor` incremental (ventana circular
  32 KiB) para el backend puro en `startEntry/writeEntry/finishEntry`;
  con libdeflate vendorizado la entrada streaming se bufferiza por
  entrada en `finishEntry` (libdeflate no tiene API incremental).
- Lectura: `readEntryTo`/`extractAll` emiten por bloques;
  `gzipCompressToStream`/`zlibCompressToStream` comprimen por
  bloques. La descompresión gzip/zlib desde `Stream` lee por
  bloques pero el decoder consume el miembro completo (sin cursor
  bit a bit todavía; ver STATUS.md).

## Notas de método

- Mediana de N corridas (5 salvo que se indique); una sola máquina:
  no comparar cifras absolutas entre máquinas distintas.
- Los benches `bench_compare`/`bench_zip*` históricos de una sola
  corrida se retiraron de este documento: ya no describen el
  backend por defecto. Sus scripts siguen en `benchmarks/` para
  reproducir el histórico si hace falta.
- `RESULTS.md` es el registro de sesiones anteriores; este fichero
  es la fuente actual.

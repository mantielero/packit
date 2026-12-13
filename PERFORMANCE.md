# PERFORMANCE.md

Baseline de rendimiento para `packit`.

> Estado: baseline reproducible (Phase 0). El baseline oficial es `benchmarks/bench_baseline.nim` (mediana de N corridas, CSV). Los resultados históricos de una sola corrida se mantienen abajo como referencia.

## Baseline oficial (Phase 0)

Comando:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim --runs:3 --csv:benchmarks/baseline_release_orc.csv
```

- Artefacto CSV: `benchmarks/baseline_release_orc.csv`
- Métricas: mediana de `write`, `open+list`, `read+extract` (ms)
- Corpus: text/zeros/random/mixed + muchos ficheros pequeños

## Entorno

- Fecha: 2026-12-11
- OS/CPU: Linux x86_64 (máquina local de desarrollo)
- Nim: `2.2.14`
- Flags Nim: `-d:release --mm:orc`
- zippy: `0.10.20` (Nim)
- zip-rs: `zip = 2.6.1` (`--release`, feature `deflate`)

## Cómo reproducir

### Packit vs zippy (DEFLATE codec)

```bash
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc --path:src --path:"$ZIPPY" benchmarks/bench_compare.nim
```

### Packit ZIP end-to-end

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_compare.nim
```

### zip-rs/zip2 ZIP end-to-end (referencia Rust)

```bash
mkdir -p /tmp/zip2bench/src
cp benchmarks/zip2bench_main.rs /tmp/zip2bench/src/main.rs
cat > /tmp/zip2bench/Cargo.toml << 'TOML'
[package]
name = "zip2bench"
version = "0.1.0"
edition = "2021"

[dependencies]
zip = { version = "2", default-features = false, features = ["deflate"] }
TOML
cd /tmp/zip2bench && cargo run --release
```

## Baseline: DEFLATE (packit vs zippy)

Payload: 1 MiB.

**Ratio** = tamaño comprimido / tamaño original (menor es mejor). Ej.: `1.12%` significa que el comprimido ocupa ~1.12% del original. Valores >100% indican que los datos no comprimieron (p. ej. aleatorios).

| Case | Impl | Comp (ms) | Decomp (ms) | Size (bytes) | Ratio |
|---|---|---:|---:|---:|---:|
| text-1MiB | packit | 4.00 | 3.85 | 11,752 | 1.12% |
| text-1MiB | zippy | 1.25 | 0.35 | 3,637 | 0.35% |
| random-1MiB | packit | 31.76 | 57.78 | 1,105,611 | 105.44% |
| random-1MiB | zippy | 16.02 | 0.38 | 1,048,661 | 100.01% |
| zeros-1MiB | packit | 3.77 | 2.32 | 9,149 | 0.87% |
| zeros-1MiB | zippy | 1.42 | 0.17 | 1,033 | 0.10% |

Observaciones:
- `zippy` es mucho más rápido (especialmente en descompresión) y produce mejor ratio.
- `packit` usa deflate puro Nim MVP (LZ77 greedy + Huffman fijo; sin compresión Huffman dinámica ni optimizaciones de hot path). La brecha es esperada.

## Baseline: ZIP end-to-end (packit vs zip-rs/zip2)

Mismo payload repetitivo por entrada.

| Case | Impl | Write (ms) | Read/Extract (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| 1KiB x 100 deflate | packit | 2.15 | 0.88 | 17,702 |
| 1KiB x 100 deflate | zip-rs/zip2 | 11.23 | 1.40 | 17,702 |
| 64KiB x 20 deflate | packit | 7.80 | 5.71 | 17,922 |
| 64KiB x 20 deflate | zip-rs/zip2 | 4.81 | 0.78 | 8,062 |
| 1MiB x 5 deflate | packit | 29.56 | 23.94 | 59,262 |
| 1MiB x 5 deflate | zip-rs/zip2 | 11.83 | 3.28 | 18,692 |
| 1MiB x 5 store | packit | 13.22 | 29.52 | 5,243,382 |
| 1MiB x 5 store | zip-rs/zip2 | 2.65 | 0.79 | 5,243,382 |

Observaciones:
- `store`: tamaños iguales; zip-rs es más rápido en write/read.
- `deflate`: zip-rs (flate2) comprime mucho mejor y suele ganar en tiempo; packit paga el compresor deflate MVP.
- El caso pequeño `1KiB x 100` favoreció a packit en esta corrida, pero no debe sobreinterpretarse (microbenchmark, una corrida).

## Cuellos de botella probables (hipótesis, confirmar con profiling)

- Compresión deflate: algoritmo MVP (matching/Huffman fijo), copias/buffers.
- Descompresión deflate: lectura bit a bit / manejo de buffers / overhead por llamada.
- ZIP read: parsing/normalización/copies; oportunidades en indexación y lectura selectiva.
- ZIP write/read I/O: copias a memoria, asignaciones por entrada, CRC/buffering.
- Store: debería acercarse más a límite de memoria/E/S; la diferencia con zip2 indica overhead de copia/IO.

## Baseline: ZIP selectivo (lazy open)

Comandos:

```bash
nim c -r -d:release --mm:orc --path:src benchmarks/bench_zip_selective.nim

# zip-rs/zip2 (mismo escenario)
cp benchmarks/zip2bench_selective.rs /tmp/zip2bench/src/main.rs
cd /tmp/zip2bench && cargo run --release
```

Escenario: ZIP deflate con 1000 entradas x 64 KiB.

| Operación | packit | zip-rs/zip2 |
|---|---:|---:|
| archive size | 1,140,802 B | 684,802 B |
| build archive | 369.02 ms | 258.47 ms |
| open + list (EOCD+CD) | 0.62 ms | 3.01 ms |
| extract one entry | 0.33 ms | 0.04 ms |
| extract all | 282.52 ms | 24.74 ms |

Notas:
- Confirma que `openZipFile` no carga payloads al abrir/listar (lectura lazy por rango).
- `extract one/all` en packit están dominados por el decompresor deflate MVP y copias/buffers; zip2 usa flate2 (muy optimizado) y además comprime mejor el payload de prueba.

## Backend opcional: zippy deflate (`-d:packitZippyDeflate`)

Mismo benchmark ZIP end-to-end, compilando packit con backend deflate de zippy (sin acoplar contenedor ZIP a zippy; módulo opcional).

Comando:

```bash
ZIPPY=$(nimble path zippy | head -n1)
nim c -r -d:release --mm:orc -d:packitZippyDeflate --path:src --path:"$ZIPPY" benchmarks/bench_zip_compare.nim
```

| Case | Impl | Write (ms) | Read (ms) | Archive (bytes) |
|---|---|---:|---:|---:|
| 1KiB x 100 deflate | packit + zippy | 1.06 | 0.63 | 17,702 |
| 1KiB x 100 deflate | packit (propio) | 2.15 | 0.88 | 17,702 |
| 64KiB x 20 deflate | packit + zippy | 4.66 | 2.69 | 8,062 |
| 64KiB x 20 deflate | packit (propio) | 7.80 | 5.71 | 17,922 |
| 1MiB x 5 deflate | packit + zippy | 16.42 | 10.91 | 18,687 |
| 1MiB x 5 deflate | packit (propio) | 29.56 | 23.94 | 59,262 |
| 1MiB x 5 store | packit + zippy | 12.18 | 11.66 | 5,243,382 |

Nota: confirma el ROI de usar zippy como backend deflate (mejor ratio y velocidad) manteniendo separación contenedor/codec.

## Próximos pasos (según roadmap)

1. Convertir baseline a CSV + múltiples repeticiones/mediana.
2. Añadir benchmarks de: abrir ZIP, listar, buscar por nombre, extraer 1 entrada, extraer todo, muchos archivos pequeños.
3. Perfilar antes de optimizar (I/O vs codec).
4. Milestone 2: `SequentialReader`/`SeekableReader` + buffers reutilizables + caminos especializados memoria/archivo.
5. Optimizar deflate propio (inflate primero) o consolidar backend zippy como opción por defecto configurable.
6. Repetir benchmark después de cada cambio.

## Streaming de lectura (memoria acotada)

`readEntryTo(entry, destino)` y `extractAll` emiten la salida en bloques. Para
entradas `deflate`, `inflateToSink` mantiene solo una ventana de 32 KiB de
historial (más un buffer de flush de 16 KiB) en lugar del payload completo.

Medición local (Linux, `-d:release --mm:orc`, payload de 8 MiB deflate,
mediana de 7 repeticiones):

| Ruta | Tiempo (ms) | Memoria de salida |
|---|---:|---|
| `readEntryData` (buffer completo) | 24 | O(n) |
| `readEntryTo` (sink por bloques) | 28 | ~O(1) (ventana 32 KiB) |

El coste (~15-20%) se debe al copiado por bloques; a cambio, extraer entradas
grandes ya no requiere materializar la salida completa en memoria. El input
comprimido sí se mantiene en memoria (se lee del archivo por rango).

## Backend opcional: libdeflate (`-d:packitLibdeflate`)

Mismo benchmark oficial, comparando el deflate puro Nim (default) contra
libdeflate del sistema. Medido en esta máquina (`-d:release --mm:orc`,
mediana de 3):

```bash
# puro (default)
nim c -r -d:release --mm:orc --path:src benchmarks/bench_baseline.nim --runs:3
# libdeflate
nim c -r -d:release --mm:orc -d:packitLibdeflate --path:src benchmarks/bench_baseline.nim --runs:3
```

| Caso | Métrica | Puro Nim | libdeflate | Mejora |
|---|---|---:|---:|---:|
| text 1MiB deflate | write | 4.39 ms | 2.46 ms | 1.8× |
| text 1MiB deflate | read/extract | 2.99 ms | 0.97 ms | 3.1× |
| text 1MiB deflate | archive | 11,866 B | 3,793 B | −68% |
| zeros 1MiB deflate | archive | 9,263 B | 1,184 B | −87% |
| random 256KiB×4 deflate | write | 31.48 ms | 10.25 ms | 3.1× |
| random 256KiB×4 deflate | read/extract | 55.49 ms | 1.02 ms | 54× |
| mixed 64KiB×20 deflate | write | 22.44 ms | 7.55 ms | 3.0× |
| mixed 64KiB×20 deflate | read/extract | 37.55 ms | 2.27 ms | 17× |

Notas:

- Precedencia si se combinan flags: libdeflate > zippy > puro Nim
  (explicitado en `registry.makeCodec`).
- La descompresión one-shot de libdeflate necesita tamaño: el adapter
  estima desde el input y crece por duplicado ante
  `LIBDEFLATE_INSUFFICIENT_SPACE` (=3), recreando el decompressor en
  cada retry. Nunca asigna el límite `maxDecompressedSize` (1 GiB en
  ZIP por defecto) como buffer inicial.
- Artefacto: `benchmarks/baseline_release_orc.csv` sigue siendo el
  baseline puro por defecto; estos números son comparación local, no
  un reemplazo del artefacto commiteado.

## Paralelismo por entrada (`workers`, Fase 4)

`addEntriesParallel` / `readAllEntriesParallel` comprimen/descomprimen
entradas independientes en hilos (`workers` en `ZipWriteOptions` /
`ZipReadOptions`; 0 = secuencial por defecto, requiere
`--threads:on`). La escritura de headers/payloads sigue siendo
secuencial y en orden en el hilo llamante, así que el archivo es
idéntico al secuencial. Medido en esta máquina (16 cores,
`-d:release --mm:orc --threads:on`, mediana de 5):

```bash
nim c -r -d:release --mm:orc --threads:on --path:src benchmarks/bench_parallel.nim
nim c -r -d:release --mm:orc --threads:on -d:packitLibdeflate --path:src benchmarks/bench_parallel.nim
```

| Caso | Backend | write secuencial | write ×8 | read secuencial | read ×8 |
|---|---|---:|---:|---:|---:|
| mixed 64KiB×40 | puro | 42.51 ms | 3.71 ms (11×) | 69.23 ms | 0.68 ms (102×) |
| random 256KiB×16 | puro | 122.00 ms | 8.40 ms (15×) | 207.20 ms | 1.04 ms (199×) |
| text 1MiB×8 | puro | 34.34 ms | 9.12 ms (3.8×) | 23.94 ms | 1.60 ms (15×) |
| mixed 64KiB×40 | libdeflate | 15.17 ms | 3.58 ms (4.2×) | 4.56 ms | 0.58 ms (7.9×) |
| random 256KiB×16 | libdeflate | 39.13 ms | 7.45 ms (5.3×) | 3.43 ms | 1.03 ms (3.3×) |
| text 1MiB×8 | libdeflate | 17.90 ms | 8.51 ms (2.1×) | 7.41 ms | 1.84 ms (4.0×) |

Linealidad de la lectura paralela (mismo bench, 4 workers, mediana
de 3): 1.000 entradas → 3.53 ms (fichero) / 5.05 ms (memoria);
4.000 entradas → 14.32 ms / 16.60 ms. Memoria RSS estable al repetir
20–100 llamadas (meseta de allocator ~8 MB tras warmup, sin fuga
lineal).

Notas de implementación (verificadas con ASan):

- Con ORC, los `ref`/`seq` normales no son compartibles: cada job usa
  buffers `allocShared0` y metadatos escalares; el contexto del pool
  también vive en heap compartido hasta `joinThread`.
- Los `Thread` se crean directamente en slots estables de un array
  pre-dimensionado: `createThread` captura `addr(t)`, y copiar un
  `Thread` recién creado desde un temporal de bucle es
  use-after-scope (detectado por ASan).
- Los métodos del codec puro se marcaron `{.gcsafe.}` (incl. tablas
  fijas como `const`); la ruta sink con closure queda fuera del
  paralelismo por diseño.

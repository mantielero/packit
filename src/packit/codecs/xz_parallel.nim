## Parallel XZ block encoding and memory decoding.
##
## XZ blocks are independent: each block has its own LZMA2 state/dictionary
## and integrity check, so blocks may be encoded or decoded concurrently and
## emitted in order. Parallelism is opt-in through ``XzOptions.workers`` /
## ``XzDecodeOptions.workers`` (default 0 = sequential) and requires
## ``--threads:on``; without threads every path falls back to sequential.
##
## Thread-safety model (ORC), matching ``zip_parallel.nim``: workers only
## read the caller's immutable input buffer (raw pointer + scalar block
## offsets) and write their own shared-memory job slot/output buffer.
## In the parallel decoder a worker writes directly into its disjoint slice
## of the caller's preallocated final output buffer; offsets are prefix sums
## of validated index sizes, each write is bounded by the job's ``outCap``
## and the worker verifies its decoded length matches that cap before the
## caller exposes the result. Nim ref/seq values are never shared across
## threads; codec states, options, filters and temporary decode/encode
## buffers are thread-local. Worker-allocated output buffers are freed by
## the worker itself after the caller copies them. Shared block metadata is
## serialized into plain scalar records; no GC-managed memory crosses a
## thread boundary. The ``cast(gcsafe)`` around the codec calls only covers
## thread-local closures/states (Nim's effect system does not infer this for
## the polymorphic sink closures); ORC allocations stay on the owning
## thread's heap and the compressed/decoded bytes are copied through shared
## raw memory.

import ./xz_parallel_common
import ./xz_parallel_enc
import ./xz_parallel_dec

export xz_parallel_common
export xz_parallel_enc
export xz_parallel_dec


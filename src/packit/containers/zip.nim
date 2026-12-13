## ZIP container (Phase 1).
##
## Supports reading and writing .zip archives with Store (0) and Deflate (8).
## The design keeps container logic separate from codec implementations.

import ./zip_format
import ./zip_reader
import ./zip_extract
import ./zip_writer
import ./zip_stream_writer
import ./zip_append
import ./zip_parallel
export zip_format
export zip_reader
export zip_extract
export zip_writer
export zip_stream_writer
export zip_append
export zip_parallel

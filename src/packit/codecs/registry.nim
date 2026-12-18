## Codec registry.
##
## Maps `CodecKind` to concrete implementations. Kept separate from
## `codec_base` to avoid import cycles and from the ZIP container so other
## containers/codecs can reuse it.
##
## Deflate backend selection (Paso 3):
##   default                 vendored libdeflate (statically compiled,
##                           no system package needed)
##   -d:packitLibdeflateSystem  system libdeflate (`-ldeflate`)
##   -d:packitPure           pure Nim; add `-d:packitZippyDeflate`
##                           (+ zippy on the path) for the zippy backend
##   -d:packitLibdeflate     legacy alias for the system library
## zstd: own pure-Nim codec (`zstd_pure`) by default; `-d:packitZstd`
## selects the libzstd FFI codec (`zstd_codec`).
## The pure-Nim core remains available and is what `-d:packitPure`
## selects; see AGENTS.md ("Pure Nim by Default" was superseded by
## the Paso 3 decision to vendor libdeflate as the default backend).

import ../types
import ../errors
import ./codec_base
import ./store
import ./deflate
when defined(packitZippyDeflate):
  import ./zippy_deflate
when not defined(packitPure):
  import ./libdeflate_deflate
when defined(packitZstd):
  import ./zstd_codec
else:
  import ./zstd_pure
export codec_base

proc makeCodec*(kind: CodecKind): Codec =
  ## Create the default codec implementation for `kind`.
  case kind
  of ccStore: Codec(newStoreCodec())
  of ccDeflate:
    when not defined(packitPure):
      Codec(newLibdeflateCodec())
    elif defined(packitZippyDeflate):
      Codec(newZippyDeflateCodec())
    else:
      Codec(newDeflateCodec())
  of ccZstd:
    when defined(packitZstd):
      Codec(newZstdCodec())
    else:
      Codec(newPureZstdCodec())
  else:
    raise packitUnsupported("No codec implementation for: " & $kind)

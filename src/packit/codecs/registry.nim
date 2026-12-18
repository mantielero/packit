## Codec registry.
##
## Maps `CodecKind` to concrete implementations. Kept separate from
## `codec_base` to avoid import cycles and from the ZIP container so other
## containers/codecs can reuse it.
##
## Deflate backend selection:
##   default                    pure-Nim deflate (`deflate.nim`)
##   -d:packitLibdeflate        vendored libdeflate (statically compiled,
##                              no system package needed)
##   -d:packitLibdeflateSystem  system libdeflate (`-ldeflate`)
##   -d:packitZippyDeflate      zippy backend (+ zippy on the path)
## Precedence when several flags are given: libdeflate > zippy > pure.
## `-d:packitPure` is accepted as a legacy no-op (pure is the default).
## zstd: own pure-Nim codec (`zstd_pure`) by default; `-d:packitZstd`
## selects the libzstd FFI codec (`zstd_codec`).

import ../types
import ../errors
import ./codec_base
import ./store
import ./deflate
when defined(packitZippyDeflate):
  import ./zippy_deflate
when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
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
    when defined(packitLibdeflate) or defined(packitLibdeflateSystem):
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

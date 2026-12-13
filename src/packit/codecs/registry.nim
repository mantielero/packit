## Codec registry.
##
## Maps `CodecKind` to concrete implementations. Kept separate from
## `codec_base` to avoid import cycles and from the ZIP container so other
## containers/codecs can reuse it.

import ../types
import ../errors
import ./codec_base
import ./store
import ./deflate
when defined(packitZippyDeflate):
  import ./zippy_deflate
when defined(packitLibdeflate):
  import ./libdeflate_deflate
when defined(packitZstd):
  import ./zstd_codec
export codec_base

proc makeCodec*(kind: CodecKind): Codec =
  ## Create the default codec implementation for `kind`.
  ##
  ## Deflate backend precedence when several flags are given:
  ## libdeflate (`-d:packitLibdeflate`) > zippy
  ## (`-d:packitZippyDeflate`) > pure Nim (default, no flag).
  case kind
  of ccStore: Codec(newStoreCodec())
  of ccDeflate:
    when defined(packitLibdeflate):
      Codec(newLibdeflateCodec())
    elif defined(packitZippyDeflate):
      Codec(newZippyDeflateCodec())
    else:
      Codec(newDeflateCodec())
  of ccZstd:
    when defined(packitZstd):
      Codec(newZstdCodec())
    else:
      raise packitUnsupported("No codec implementation for: ccZstd (rebuild with -d:packitZstd to enable libzstd)")
  else:
    raise packitUnsupported("No codec implementation for: " & $kind)

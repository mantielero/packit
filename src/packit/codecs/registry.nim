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
export codec_base

proc makeCodec*(kind: CodecKind): Codec =
  ## Create the default codec implementation for `kind`.
  case kind
  of ccStore: Codec(newStoreCodec())
  of ccDeflate:
    when defined(packitZippyDeflate):
      Codec(newZippyDeflateCodec())
    else:
      Codec(newDeflateCodec())
  else:
    raise packitUnsupported("No codec implementation for: " & $kind)
